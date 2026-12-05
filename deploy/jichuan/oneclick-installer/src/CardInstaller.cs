// One-click installer v2 (OpenCode desktop). Compiled only with /define:CARD; the v1 build (Claude Code) does not contain any of it.
// C# 5 only (csc from .NET Framework 4.x).
#if CARD
using System;
using System.Collections;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Net;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using Microsoft.Win32;

namespace JichuanInstaller
{
    // Why the card could not be set up; each gets its own advice on the finish screen.
    enum CardProblem { None, NoPickup, NotFound, Refunded, AccountDisabled, UsedElsewhere, Unsupported, TooMany, ServerDown, Offline, BadConfig }

    class CardClaim
    {
        public string BaseUrl;
        public string ApiKey;
        public string Model;
        public string Login;
        public string Password; // null when the buyer changed it on the website
        public string LoginUrl;
        public string Spec;
        public string ExpiresAt;
        public Dictionary<string, object> Config; // the server-rendered opencode.json document
        public List<string> Mirrors = new List<string>();
    }

    class CardResult
    {
        public bool ClaimOk;
        public CardProblem Problem;
        public string ClaimNote;
        public bool EnvOk;
        public bool ConfigOk;
        public bool RgOk;
        public bool InstallOk;
        public string InstallDir;
        public string OpenCodeExe;
        public string AccountFile;
        public string JsoncNote;
        public string FailStage;
        public string Fail; // customer-readable reason of the step that stopped the run
    }

    static class CardConst
    {
        public const string OcVersion = "2.4.4";
        public const string RgVersion = "15.2.0";
        public const long MinFreeBytes = 1500L * 1024 * 1024;
        public const string AccountFileName = "济川AI-账号信息.txt";

        // Official release assets; sha256 values are pinned (DESIGN section 9, ripgrep values from opencode core/src/ripgrep/binary.ts).
        public static readonly Dictionary<string, string> Sha = new Dictionary<string, string>
        {
            { "opencode-desktop-win-x64.exe", "7c04e403e888274099c99e2b6c7e92aa56e840be54d839f13f0931c5c5b94fbb" },
            { "opencode-desktop-win-arm64.exe", "e34b43f94113cedfa91a04949895ce176c80789a21599ccdda5dfe364e4a0868" },
            { "ripgrep-15.2.0-x86_64-pc-windows-msvc.zip", "71b2fef860abe467217a538ff31de02f5258807c0129f771846f87bd029aafc5" },
            { "ripgrep-15.2.0-aarch64-pc-windows-msvc.zip", "e4abca10c3a64ebea742667dd7009449d49403db5460dd6873e389fa2945360f" },
        };

        public static readonly string[] OpenCodeBases =
        {
            "https://dl.jichuanai.com/oneclick/opencode/v2.4.4",
            "https://github.com/anomalyco/opencode/releases/download/v2.4.4",
        };

        public static readonly string[] RipgrepBases =
        {
            "https://dl.jichuanai.com/oneclick/ripgrep/15.2.0",
            "https://github.com/BurntSushi/ripgrep/releases/download/15.2.0",
        };
    }

    // Everything that can be redirected by a test scenario. Every override works only when JC_INSTALLER_TEST_HOME is set.
    class CardTest
    {
        public bool On;
        public string[] Mirrors;
        public Dictionary<string, string> Sha;
        public int OsMajor;
        public string Arch;
        public long FreeMb;

        public static CardTest Load(Env env)
        {
            var t = new CardTest { On = env.Test, FreeMb = -1 };
            if (!env.Test) return t;
            t.Mirrors = Env.Split(Environment.GetEnvironmentVariable("JC_INSTALLER_TEST_MIRROR"), null);
            string sha = Environment.GetEnvironmentVariable("JC_INSTALLER_TEST_SHA");
            if (!string.IsNullOrEmpty(sha))
            {
                t.Sha = new Dictionary<string, string>();
                foreach (var part in sha.Split(new[] { ';' }, StringSplitOptions.RemoveEmptyEntries))
                {
                    int eq = part.IndexOf('=');
                    if (eq > 0) t.Sha[part.Substring(0, eq)] = part.Substring(eq + 1);
                }
            }
            int major;
            if (int.TryParse(Environment.GetEnvironmentVariable("JC_INSTALLER_TEST_OSMAJOR"), out major)) t.OsMajor = major;
            t.Arch = Environment.GetEnvironmentVariable("JC_INSTALLER_TEST_ARCH");
            long mb;
            if (long.TryParse(Environment.GetEnvironmentVariable("JC_INSTALLER_TEST_FREE_MB"), out mb)) t.FreeMb = mb;
            return t;
        }
    }

    // Resumable, multi-source, hash-checked download.
    static class CardNet
    {
        public static string TempDir(Env env)
        {
            string d = env.Test ? Path.Combine(env.Home, "Temp", "jichuan-oneclick") : Path.Combine(Path.GetTempPath(), "jichuan-oneclick");
            Directory.CreateDirectory(d);
            return d;
        }

        static void DownloadOnce(string url, string part, Net.ProgressFn progress, bool direct)
        {
            long have = File.Exists(part) ? new FileInfo(part).Length : 0;
            var req = Net.NewRequest(url, "GET", 60000, direct);
            req.AutomaticDecompression = DecompressionMethods.None;
            if (have > 0) req.AddRange(have);
            HttpWebResponse resp;
            try { resp = (HttpWebResponse)req.GetResponse(); }
            catch (WebException ex)
            {
                var er = ex.Response as HttpWebResponse;
                // 416: the partial file already covers the whole resource; the hash check decides.
                if (er != null && (int)er.StatusCode == 416) { er.Close(); return; }
                if (er != null) { int code = (int)er.StatusCode; er.Close(); throw new HttpFailure(code, "", "HTTP " + code); }
                throw;
            }
            using (resp)
            using (var src = resp.GetResponseStream())
            {
                bool resumed = have > 0 && (int)resp.StatusCode == 206;
                if (!resumed) have = 0;
                long total = resp.ContentLength > 0 ? resp.ContentLength + have : -1;
                using (var dst = new FileStream(part, resumed ? FileMode.Append : FileMode.Create, FileAccess.Write))
                {
                    long done = have;
                    var buf = new byte[1 << 16];
                    int n;
                    var last = DateTime.MinValue;
                    while ((n = src.Read(buf, 0, buf.Length)) > 0)
                    {
                        dst.Write(buf, 0, n);
                        done += n;
                        if (progress != null && (DateTime.Now - last).TotalMilliseconds > 200)
                        {
                            last = DateTime.Now;
                            progress(done, total);
                        }
                    }
                    if (progress != null) progress(done, total);
                    if (total > 0 && done != total) throw new IOException("download truncated");
                }
            }
        }

        static void DownloadWithProxyFallback(string url, string part, Net.ProgressFn progress)
        {
            try { DownloadOnce(url, part, progress, false); }
            catch (WebException ex)
            {
                if (!Net.ProxyLooksDead(ex, url)) throw;
                Log.Write("proxy unreachable (" + ex.Status + "), retrying direct: " + new Uri(url).Host);
                DownloadOnce(url, part, progress, true);
            }
        }

        // Tries each URL in order (3 resumed attempts each) and returns the host that served a file whose sha256 matches.
        // On a hash mismatch the partial file is dropped and the next URL is tried; nothing unverified is ever left at dest.
        public static string Fetch(IList<string> urls, string sha256, string dest, Net.ProgressFn progress, out long bytes, out string lastError)
        {
            bytes = 0;
            lastError = "连不上下载服务器";
            if (File.Exists(dest))
            {
                if (Hash.Sha256Hex(dest) == sha256) { bytes = new FileInfo(dest).Length; return "cache"; }
                Installer.TryDelete(dest);
            }
            string part = dest + ".part";
            foreach (var url in urls)
            {
                string host;
                try { host = new Uri(url).Host; } catch { continue; }
                bool hashBad = false;
                for (int attempt = 1; attempt <= 3 && !hashBad; attempt++)
                {
                    try
                    {
                        DownloadWithProxyFallback(url, part, progress);
                        if (!File.Exists(part)) throw new IOException("download truncated");
                        if (Hash.Sha256Hex(part) != sha256)
                        {
                            Log.Write("sha256 mismatch from " + host);
                            Installer.TryDelete(part);
                            lastError = "下载的文件校验不通过，已拒绝安装";
                            hashBad = true;
                            break;
                        }
                        bytes = new FileInfo(part).Length;
                        if (File.Exists(dest)) File.Delete(dest);
                        File.Move(part, dest);
                        return host;
                    }
                    catch (HttpFailure hf)
                    {
                        Log.Write("download " + host + " -> " + hf.Status);
                        lastError = "下载地址没响应";
                        Installer.TryDelete(part);
                        break; // a 404 / 5xx will not fix itself in a few seconds: next mirror
                    }
                    catch (Exception ex)
                    {
                        Log.Write("download " + host + " attempt " + attempt + " failed: " + ex.Message);
                        lastError = Installer.Friendly(ex);
                        if (attempt < 3) Thread.Sleep(Env.TestSleep(500));
                    }
                }
            }
            return null;
        }
    }

    class CardInstaller
    {
        static readonly Regex SourceBad = new Regex("[^A-Za-z0-9._:/-]");

        readonly Env env;
        readonly CardTest test;
        readonly IUi ui;
        readonly string pickup;
        readonly string nonce = Guid.NewGuid().ToString("N");
        string reportBase;
        string secret; // the API key: scrubbed from anything that leaves this PC
        bool isArm;

        public CardInstaller(Env env, IUi ui, string pickup)
        {
            this.env = env;
            this.test = CardTest.Load(env);
            this.ui = ui;
            this.pickup = pickup;
        }

        // ---------------------------------------------------------------- report (no secrets)
        void Report(string stage, string source, long bytes, long ms, bool ok, string err)
        {
            if (reportBase == null) return;
            try
            {
                string src = SourceBad.Replace(source ?? "", "");
                if (src.Length > 64) src = src.Substring(0, 64);
                string e = err ?? "";
                if (secret != null && secret.Length > 0) e = e.Replace(secret, "***");
                if (e.Length > 200) e = e.Substring(0, 200);
                string body = "{\"pickup\":" + Json.Quote(pickup) + ",\"stage\":" + Json.Quote(stage) + ",\"source\":" + Json.Quote(src)
                    + ",\"bytes\":" + bytes + ",\"ms\":" + ms + ",\"ok\":" + (ok ? "true" : "false") + ",\"err\":" + Json.Quote(e) + "}";
                Net.PostJson(reportBase.TrimEnd('/') + "/api/v1/oneclick/report", body, 10000);
            }
            catch (Exception ex) { Log.Write("report " + stage + " failed: " + ex.Message); }
        }

        static long Ms(DateTime t0) { return (long)(DateTime.Now - t0).TotalMilliseconds; }

        // ---------------------------------------------------------------- run
        public CardResult Run()
        {
            var r = new CardResult();
            Log.Write("card installer start test=" + env.Test + " os=" + Environment.OSVersion.Version + " pickup=" + (pickup == null ? "none" : pickup.Substring(0, 4) + "…"));

            CardClaim claim = StepClaim(r);
            if (claim == null) return Stop(r, "claim");
            if (!StepEnv(r)) return Stop(r, "env");
            StepConfig(r, claim);
            if (!r.ConfigOk) return Stop(r, "config");
            StepRipgrep(r);
            string installer = StepDownload(r, claim);
            if (installer == null) return Stop(r, "download");
            try { if (!StepInstall(r, installer)) return Stop(r, "install"); }
            finally { Installer.TryDelete(installer); }
            StepFinish(r, claim);
            Log.Write("card installer end install=" + r.InstallOk);
            return r;
        }

        CardResult Stop(CardResult r, string stage)
        {
            r.FailStage = stage;
            Log.Write("card installer stopped at " + stage + ": " + r.Fail);
            return r;
        }

        // ---------------------------------------------------------------- step 0: claim
        static CardProblem ProblemFor(HttpFailure hf)
        {
            string b = hf.Body ?? "";
            if (b.Contains("ONECLICK_REFUNDED")) return CardProblem.Refunded;
            if (b.Contains("ONECLICK_ACCOUNT_DISABLED")) return CardProblem.AccountDisabled;
            if (b.Contains("ONECLICK_USED_ELSEWHERE")) return CardProblem.UsedElsewhere;
            if (b.Contains("ONECLICK_UNSUPPORTED")) return CardProblem.Unsupported;
            if (b.Contains("ONECLICK_NOT_FOUND")) return CardProblem.NotFound;
            if (hf.Status == 429) return CardProblem.TooMany;
            return CardProblem.ServerDown;
        }

        public static string ProblemText(CardProblem p)
        {
            switch (p)
            {
                case CardProblem.NoPickup: return "文件名里没有找到领取号";
                case CardProblem.NotFound: return "这个领取号无效或已过期（72 小时内有效）";
                case CardProblem.Refunded: return "这张卡已退款或停用";
                case CardProblem.AccountDisabled: return "账号已停用，请联系客服";
                case CardProblem.UsedElsewhere: return "这张卡已在网站兑换，请登录网站按教程配置";
                case CardProblem.Unsupported: return "这张卡暂不支持一键安装，请按发货消息里的三步开通";
                case CardProblem.TooMany: return "操作太频繁了";
                case CardProblem.ServerDown: return "济川AI服务器暂时没响应";
                case CardProblem.Offline: return "连不上济川AI服务器";
                case CardProblem.BadConfig: return "服务器返回的配置不对";
                default: return "没领到配置";
            }
        }

        CardClaim StepClaim(CardResult r)
        {
            ui.Step(0, StepState.Running, "正在领取你的配置…");
            if (string.IsNullOrEmpty(pickup))
            {
                r.Problem = CardProblem.NoPickup;
                r.ClaimNote = ProblemText(r.Problem);
                r.Fail = r.ClaimNote;
                ui.Step(0, StepState.Failed, r.ClaimNote);
                return null;
            }
            var t0 = DateTime.Now;
            CardClaim claim = null;
            CardProblem problem = CardProblem.Offline;
            string via = null;
            // Two passes over cn then jc: a transient failure on both gets one more chance after a pause.
            for (int pass = 0; pass < 2 && claim == null; pass++)
            {
                if (pass == 1)
                {
                    if (problem != CardProblem.ServerDown && problem != CardProblem.Offline) break;
                    Thread.Sleep(Env.TestSleep(2000));
                }
                foreach (var b in env.RedeemBases)
                {
                    bool stop = false;
                    for (int busy = 0; busy <= 3; busy++)
                    {
                        try
                        {
                            string body = Net.PostJson(b.TrimEnd('/') + "/api/v1/oneclick/claim",
                                "{\"pickup\":" + Json.Quote(pickup) + ",\"nonce\":" + Json.Quote(nonce)
                                + ",\"client\":{\"os\":\"windows\",\"arch\":\"" + (Installer.IsArm64() ? "arm64" : "x64") + "\",\"ver\":\"card-1\"}}", 30000);
                            claim = ParseClaim(body);
                            if (claim == null) { Log.Write("claim " + b + ": unexpected body"); problem = CardProblem.BadConfig; }
                            else { via = b; }
                            stop = true;
                            break;
                        }
                        catch (HttpFailure hf)
                        {
                            Log.Write("claim " + b + " -> " + hf.Status);
                            if (hf.Status == 409 && (hf.Body ?? "").Contains("ONECLICK_BUSY") && busy < 3)
                            {
                                ui.Step(0, StepState.Running, "正在处理，稍等一下…");
                                Thread.Sleep(Env.TestSleep(1000 << busy));
                                continue;
                            }
                            problem = ProblemFor(hf);
                            // A bare nginx 404 / 5xx tries the next host; our own answers are final.
                            if (problem != CardProblem.ServerDown) stop = true;
                            break;
                        }
                        catch (Exception ex)
                        {
                            Log.Write("claim " + b + " failed: " + ex.Message);
                            problem = CardProblem.Offline;
                            break;
                        }
                    }
                    if (stop) break;
                }
            }
            if (claim == null)
            {
                r.Problem = problem;
                r.ClaimNote = ProblemText(problem);
                r.Fail = r.ClaimNote;
                ui.Step(0, StepState.Failed, r.ClaimNote);
                return null;
            }
            reportBase = via;
            secret = claim.ApiKey;
            r.ClaimOk = true;
            r.ClaimNote = "已领取，默认型号 " + claim.Model;
            Log.Write("claimed via " + via);
            ui.Step(0, StepState.Done, r.ClaimNote);
            Report("claim", new Uri(via).Host, 0, Ms(t0), true, "");
            return claim;
        }

        static bool AcceptableUrl(string url)
        {
            Uri u;
            if (!Uri.TryCreate(url, UriKind.Absolute, out u)) return false;
            return u.Scheme == "https" && (u.Host == "jichuanai.com" || u.Host.EndsWith(".jichuanai.com"));
        }

        static string Str(Dictionary<string, object> d, string key)
        {
            object v;
            return d != null && d.TryGetValue(key, out v) ? v as string : null;
        }

        static Dictionary<string, object> Obj(Dictionary<string, object> d, string key)
        {
            object v;
            return d != null && d.TryGetValue(key, out v) ? v as Dictionary<string, object> : null;
        }

        // The block that holds the endpoint settings: v1 shape "options", native shape "settings".
        static string BaseUrlOf(Dictionary<string, object> block)
        {
            return Str(Obj(block, "options"), "baseURL") ?? Str(Obj(block, "settings"), "baseURL");
        }

        CardClaim ParseClaim(string body)
        {
            var root = Json.ParseObject(body);
            var data = root != null && root.ContainsKey("data") ? root["data"] as Dictionary<string, object> : null;
            if (data == null) return null;
            string key = Str(data, "api_key"), model = Str(data, "model"), baseUrl = Str(data, "base_url");
            var oc = Obj(data, "opencode");
            var cfg = Obj(oc, "config");
            if (string.IsNullOrEmpty(key) || string.IsNullOrEmpty(model) || cfg == null || !AcceptableUrl(baseUrl)) return null;
            if (string.IsNullOrEmpty(Str(cfg, "model"))) return null;
            // The provider block must point at our own https endpoint, whichever shape the server rendered.
            Dictionary<string, object> block = null;
            foreach (var shape in new[] { "provider", "providers" })
            {
                var m = Obj(cfg, shape);
                var b = Obj(m, "jichuan");
                if (b != null) { block = b; break; }
            }
            string cfgBase = BaseUrlOf(block);
            if (block == null || cfgBase == null || !AcceptableUrl(cfgBase)) return null;

            var acct = Obj(data, "account");
            var card = Obj(data, "card");
            var c = new CardClaim
            {
                BaseUrl = baseUrl, ApiKey = key, Model = model, Config = cfg,
                Login = Str(acct, "login"), Password = Str(acct, "password"), LoginUrl = Str(acct, "login_url"),
                Spec = Str(card, "spec"), ExpiresAt = Str(card, "expires_at")
            };
            object mirrors;
            if (data.TryGetValue("mirrors", out mirrors) && mirrors is IEnumerable && !(mirrors is string))
            {
                foreach (var item in (IEnumerable)mirrors)
                {
                    string url = item as string;
                    var d = item as Dictionary<string, object>;
                    if (url == null && d != null) url = Str(d, "url");
                    if (!string.IsNullOrEmpty(url)) c.Mirrors.Add(url);
                }
            }
            return c;
        }

        // ---------------------------------------------------------------- step 1: environment
        bool StepEnv(CardResult r)
        {
            ui.Step(1, StepState.Running, "正在检查电脑…");
            var t0 = DateTime.Now;
            int major = test.On && test.OsMajor > 0 ? test.OsMajor : Environment.OSVersion.Version.Major;
            isArm = test.On && test.Arch != null ? test.Arch == "arm64" : Installer.IsArm64();
            string err = null;
            if (major < 10) err = "这台电脑的系统太旧了，需要 Windows 10 或 Windows 11（64 位）";
            else if (!Environment.Is64BitOperatingSystem && !(test.On && test.Arch != null)) err = "这台电脑是 32 位系统，需要 Windows 10 或 Windows 11（64 位）";
            else
            {
                err = CheckDisk();
            }
            if (err != null)
            {
                r.Fail = err;
                ui.Step(1, StepState.Failed, err);
                Report("env", "", 0, Ms(t0), false, err);
                return false;
            }
            r.EnvOk = true;
            ui.Step(1, StepState.Done, "Windows " + major + "，" + (isArm ? "ARM64" : "64 位"));
            Report("env", "", 0, Ms(t0), true, "");
            return true;
        }

        string CheckDisk()
        {
            try
            {
                long freeLocal = test.On && test.FreeMb >= 0 ? test.FreeMb * 1024 * 1024 : new DriveInfo(Path.GetPathRoot(env.LocalAppData)).AvailableFreeSpace;
                if (freeLocal < CardConst.MinFreeBytes)
                    return "C 盘空间不够：需要至少 1.5GB 空闲，现在只剩 " + (freeLocal >> 20) + "MB。请先清理一些文件再运行";
            }
            catch (Exception ex) { Log.Write("free space check skipped: " + ex.Message); }
            return null;
        }

        // ---------------------------------------------------------------- step 2: opencode.json + ripgrep
        string ConfigDir { get { return Path.Combine(env.Home, ".config", "opencode"); } }

        string RgTarget()
        {
            string cache = env.Test ? null : Environment.GetEnvironmentVariable("XDG_CACHE_HOME");
            if (string.IsNullOrEmpty(cache)) cache = Path.Combine(env.Home, ".cache");
            return Path.Combine(cache, "opencode", "bin", "rg.exe");
        }

        static string StripJsonc(string text)
        {
            var sb = new StringBuilder();
            int i = 0, n = text.Length;
            while (i < n)
            {
                char c = text[i];
                if (c == '"')
                {
                    sb.Append(c); i++;
                    while (i < n)
                    {
                        sb.Append(text[i]);
                        if (text[i] == '\\' && i + 1 < n) { sb.Append(text[i + 1]); i += 2; continue; }
                        if (text[i] == '"') { i++; break; }
                        i++;
                    }
                    continue;
                }
                if (c == '/' && i + 1 < n && text[i + 1] == '/') { while (i < n && text[i] != '\n') i++; continue; }
                if (c == '/' && i + 1 < n && text[i + 1] == '*')
                {
                    i += 2;
                    while (i + 1 < n && !(text[i] == '*' && text[i + 1] == '/')) i++;
                    i += 2;
                    continue;
                }
                sb.Append(c); i++;
            }
            // trailing commas before } or ]
            return Regex.Replace(sb.ToString(), @",(\s*[}\]])", "$1");
        }

        // Merges the server-rendered document into whatever the buyer already has: only provider "jichuan",
        // model, small_model, disabled_providers (union) and share are ours; every other key stays.
        void WriteOpenCodeConfig(CardResult r, CardClaim claim)
        {
            string jsonPath = Path.Combine(ConfigDir, "opencode.json");
            string jsoncPath = Path.Combine(ConfigDir, "opencode.jsonc");
            Dictionary<string, object> baseObj = null;
            if (File.Exists(jsoncPath))
            {
                // opencode.jsonc wins over opencode.json inside OpenCode, so it would hide our provider: keep a copy and move it aside.
                try
                {
                    baseObj = Json.ParseObject(StripJsonc(File.ReadAllText(jsoncPath, Encoding.UTF8)));
                    r.JsoncNote = baseObj != null
                        ? "你原来的 opencode.jsonc 已备份，内容已合并进 opencode.json"
                        : "你原来的 opencode.jsonc 已备份（里面的设置没能自动合并，需要的话请手动搬过来）";
                }
                catch (Exception ex)
                {
                    Log.Write("opencode.jsonc unparseable: " + ex.Message);
                    r.JsoncNote = "你原来的 opencode.jsonc 已备份（里面的设置没能自动合并，需要的话请手动搬过来）";
                }
                Installer.Backup(jsoncPath);
                File.Delete(jsoncPath);
            }
            string oldText = File.Exists(jsonPath) ? File.ReadAllText(jsonPath, Encoding.UTF8) : null;
            if (baseObj == null) baseObj = Installer.ReadObjectOrNew(jsonPath, true);

            var cfg = claim.Config;
            string ours = "jichuan";
            string wantKey = null;
            foreach (var shape in new[] { "provider", "providers" })
                if (Obj(cfg, shape) != null && Obj(Obj(cfg, shape), ours) != null) wantKey = shape;
            foreach (var shape in new[] { "provider", "providers" })
            {
                var existing = baseObj.ContainsKey(shape) ? baseObj[shape] as Dictionary<string, object> : null;
                if (shape == wantKey)
                {
                    if (existing == null) { existing = new Dictionary<string, object>(); baseObj[shape] = existing; }
                    existing[ours] = Obj(cfg, shape)[ours];
                }
                else if (existing != null) existing.Remove(ours); // the other shape must not keep a stale copy
            }
            if (!baseObj.ContainsKey("$schema") && Str(cfg, "$schema") != null) baseObj["$schema"] = Str(cfg, "$schema");
            baseObj["model"] = Str(cfg, "model");
            string small = Str(cfg, "small_model");
            if (small != null) baseObj["small_model"] = small;
            var disabled = new List<object>();
            object oldDisabled;
            if (baseObj.TryGetValue("disabled_providers", out oldDisabled) && oldDisabled is IEnumerable && !(oldDisabled is string))
                foreach (var d in (IEnumerable)oldDisabled) if (d is string && !disabled.Contains(d)) disabled.Add(d);
            if (!disabled.Contains("opencode")) disabled.Add("opencode");
            baseObj["disabled_providers"] = disabled;
            baseObj["share"] = "disabled";

            string text = Json.Pretty(baseObj);
            if (oldText != null && oldText == text && !File.Exists(jsoncPath)) { Log.Write("opencode.json already up to date"); return; }
            if (oldText != null) Installer.Backup(jsonPath);
            Installer.WriteAtomic(jsonPath, text);
            Log.Write("opencode.json written (model " + claim.Model + ")");
        }

        void StepConfig(CardResult r, CardClaim claim)
        {
            ui.Step(2, StepState.Running, "正在写入配置…");
            var t0 = DateTime.Now;
            try
            {
                WriteOpenCodeConfig(r, claim);
                r.ConfigOk = true;
                Report("config", "", 0, Ms(t0), true, "");
            }
            catch (Exception ex)
            {
                Log.Write("write opencode.json failed: " + ex);
                r.Fail = "配置写不进去：" + Installer.Friendly(ex);
                ui.Step(2, StepState.Failed, r.Fail);
                Report("config", "", 0, Ms(t0), false, r.Fail);
            }
        }

        List<string> UrlsFor(string asset, string[] bases, CardClaim claim)
        {
            var urls = new List<string>();
            if (test.On && test.Mirrors != null)
            {
                foreach (var m in test.Mirrors) urls.Add(m.TrimEnd('/') + "/" + asset);
                // Test mode may also hand-feed mirrors through the claim (http allowed on loopback only).
                if (claim != null) foreach (var u in claim.Mirrors) if (u.EndsWith("/" + asset) && u.StartsWith("http://127.0.0.1:")) { urls.Remove(u); urls.Insert(0, u); }
                return urls;
            }
            // Server-provided mirrors first, but only our own https hosts and only for this exact asset.
            if (claim != null)
                foreach (var u in claim.Mirrors)
                    if (AcceptableUrl(u) && u.EndsWith("/" + asset) && !urls.Contains(u)) urls.Add(u);
            foreach (var b in bases)
            {
                string u2 = b.TrimEnd('/') + "/" + asset;
                if (!urls.Contains(u2)) urls.Add(u2);
            }
            return urls;
        }

        string ShaFor(string asset)
        {
            string s;
            if (test.On && test.Sha != null && test.Sha.TryGetValue(asset, out s)) return s;
            return CardConst.Sha[asset];
        }

        void StepRipgrep(CardResult r)
        {
            ui.Step(2, StepState.Running, "正在放入搜索组件…");
            var t0 = DateTime.Now;
            string target = RgTarget();
            try
            {
                if (File.Exists(target) && new FileInfo(target).Length > 0)
                {
                    r.RgOk = true;
                    ui.Step(2, StepState.Done, "配置已写好，搜索组件已有");
                    return;
                }
                string zipName = "ripgrep-" + CardConst.RgVersion + (isArm ? "-aarch64" : "-x86_64") + "-pc-windows-msvc.zip";
                string zip = Path.Combine(CardNet.TempDir(env), zipName);
                long bytes; string err;
                string src = CardNet.Fetch(UrlsFor(zipName, CardConst.RipgrepBases, null), ShaFor(zipName), zip, null, out bytes, out err);
                if (src == null) throw new InstallError(err);
                try
                {
                    string tmp = target + ".jctmp";
                    Directory.CreateDirectory(Path.GetDirectoryName(target));
                    bool found = false;
                    using (var za = ZipFile.OpenRead(zip))
                    {
                        foreach (var e in za.Entries)
                        {
                            if (!e.FullName.EndsWith("/rg.exe") && e.FullName != "rg.exe") continue;
                            e.ExtractToFile(tmp, true);
                            found = true;
                            break;
                        }
                    }
                    if (!found) throw new InstallError("搜索组件的压缩包里没有 rg.exe");
                    if (File.Exists(target)) File.Delete(target);
                    File.Move(tmp, target);
                }
                finally { Installer.TryDelete(zip); }
                r.RgOk = true;
                ui.Step(2, StepState.Done, "配置已写好，搜索组件已放好");
                Report("rg", src, bytes, Ms(t0), true, "");
            }
            catch (Exception ex)
            {
                // Search tools degrade without rg.exe, but OpenCode itself still works: warn and go on.
                Log.Write("ripgrep failed: " + ex.Message);
                ui.Step(2, StepState.Warn, "配置已写好；搜索组件没放成（不影响聊天和改代码，搜索类功能可能用不了）");
                Report("rg", "", 0, Ms(t0), false, Installer.Friendly(ex));
            }
        }

        // ---------------------------------------------------------------- step 3: download OpenCode
        string AssetName { get { return "opencode-desktop-win-" + (isArm ? "arm64" : "x64") + ".exe"; } }

        string StepDownload(CardResult r, CardClaim claim)
        {
            ui.Step(3, StepState.Running, "正在下载 OpenCode（约 270MB）…");
            var t0 = DateTime.Now;
            string asset = AssetName;
            string dest = Path.Combine(CardNet.TempDir(env), asset);
            long bytes; string err;
            string src = CardNet.Fetch(UrlsFor(asset, CardConst.OpenCodeBases, claim), ShaFor(asset), dest, delegate(long done, long total)
            {
                if (total > 0) ui.Progress((int)(done * 100 / total));
                ui.Step(3, StepState.Running, "正在下载 OpenCode  " + (done >> 20) + " / " + (total > 0 ? (total >> 20).ToString() : "?") + " MB");
            }, out bytes, out err);
            ui.Progress(-1);
            if (src == null)
            {
                r.Fail = "OpenCode 没下载成功：" + err;
                ui.Step(3, StepState.Failed, r.Fail);
                Report("download", "", 0, Ms(t0), false, err);
                return null;
            }
            ui.Step(3, StepState.Done, "已下载并校验通过");
            Report("download", src, bytes, Ms(t0), true, "");
            return dest;
        }

        // ---------------------------------------------------------------- step 4: silent install
        // The per-user uninstall entry the NSIS installer writes. Test mode reads a stand-in file instead of HKCU
        // (line format: DisplayName|InstallLocation|DisplayIcon|UninstallString; the last two are optional).
        // Real OpenCode v2.4.4 leaves InstallLocation EMPTY and installs into %LOCALAPPDATA%\Programs\ai.opencode.desktop
        // (M5 cloud run), so the folder is also taken from DisplayIcon ("<dir>\OpenCode.exe,0") and UninstallString.
        static string DirFromRegistryCommand(string v)
        {
            if (string.IsNullOrEmpty(v)) return null;
            v = v.Trim();
            string path;
            if (v.StartsWith("\""))
            {
                int q = v.IndexOf('"', 1);
                if (q < 0) return null;
                path = v.Substring(1, q - 1);
            }
            else path = Regex.Replace(v, @",\s*-?\d+$", "");
            try { return Path.GetDirectoryName(path.Trim().Trim('"')); }
            catch (ArgumentException) { return null; }
        }

        static string ExistingOpenCodeDir(params string[] candidates)
        {
            foreach (var c in candidates)
            {
                if (string.IsNullOrEmpty(c)) continue;
                string d = c.Trim().Trim('"').TrimEnd('\\');
                if (d.Length > 0 && File.Exists(Path.Combine(d, "OpenCode.exe"))) return d;
            }
            return null;
        }

        string FindInstallLocation()
        {
            string found = null;
            if (env.Test)
            {
                string f = Path.Combine(env.Home, "test-hkcu-uninstall.txt");
                if (File.Exists(f))
                    foreach (var line in File.ReadAllLines(f, Encoding.UTF8))
                    {
                        var parts = line.Split('|');
                        if (parts.Length < 2 || !parts[0].StartsWith("OpenCode", StringComparison.OrdinalIgnoreCase)) continue;
                        found = ExistingOpenCodeDir(parts[1], parts.Length > 2 ? DirFromRegistryCommand(parts[2]) : null, parts.Length > 3 ? DirFromRegistryCommand(parts[3]) : null);
                        if (found != null) return found;
                    }
            }
            else
            {
                try
                {
                    using (var k = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Uninstall"))
                    {
                        if (k != null)
                            foreach (var name in k.GetSubKeyNames())
                                using (var app = k.OpenSubKey(name))
                                {
                                    string dn = app == null ? null : app.GetValue("DisplayName") as string;
                                    if (dn == null || !dn.StartsWith("OpenCode", StringComparison.OrdinalIgnoreCase)) continue;
                                    found = ExistingOpenCodeDir(app.GetValue("InstallLocation") as string,
                                        DirFromRegistryCommand(app.GetValue("DisplayIcon") as string),
                                        DirFromRegistryCommand(app.GetValue("UninstallString") as string));
                                    if (found != null) return found;
                                }
                    }
                }
                catch (Exception ex) { Log.Write("uninstall key read failed: " + ex.Message); }
            }
            found = ExistingOpenCodeDir(Path.Combine(env.LocalAppData, "Programs", "ai.opencode.desktop"), Path.Combine(env.LocalAppData, "Programs", "OpenCode"));
            if (found != null) Log.Write("install location from default path");
            return found;
        }

        // Closes OpenCode processes started from the previous install folder, by PID, never by name sweep.
        void CloseRunningOpenCode(string location)
        {
            string root = location ?? Path.Combine(env.LocalAppData, "Programs", "ai.opencode.desktop");
            if (env.Test) root = env.Home;
            foreach (var p in Process.GetProcessesByName("OpenCode"))
            {
                try
                {
                    string path = p.MainModule.FileName;
                    if (!path.StartsWith(root, StringComparison.OrdinalIgnoreCase)) continue;
                    ui.Step(4, StepState.Running, "将关闭正在运行的 OpenCode 并更新…");
                    Log.Write("closing OpenCode pid " + p.Id);
                    p.Kill();
                    p.WaitForExit(15000);
                }
                catch (Exception ex) { Log.Write("close OpenCode failed: " + ex.Message); }
                finally { p.Dispose(); }
            }
        }

        bool StepInstall(CardResult r, string installer)
        {
            ui.Step(4, StepState.Running, "正在安装 OpenCode…");
            var t0 = DateTime.Now;
            string err = null;
            try
            {
                CloseRunningOpenCode(FindInstallLocation());
                var psi = new ProcessStartInfo(installer, "/S") { UseShellExecute = false, CreateNoWindow = true, WorkingDirectory = Path.GetDirectoryName(installer) };
                using (var p = Process.Start(psi))
                {
                    if (!p.WaitForExit(env.Test ? 120000 : 600000)) { try { p.Kill(); } catch { } err = "安装超时了"; }
                    else if (p.ExitCode != 0) err = "安装程序没有正常结束（代码 " + p.ExitCode + "）";
                }
                if (err == null)
                {
                    string loc = null;
                    for (int i = 0; i < 10 && loc == null; i++)
                    {
                        loc = FindInstallLocation();
                        if (loc == null) Thread.Sleep(Env.TestSleep(1000));
                    }
                    if (loc == null) err = "装完后没找到 OpenCode，可能被安全软件拦住了";
                    else
                    {
                        r.InstallDir = loc;
                        r.OpenCodeExe = Path.Combine(loc, "OpenCode.exe");
                        // Windows: pinned version, no self-update (the configuration format could change under us).
                        string upd = Path.Combine(loc, "resources", "app-update.yml");
                        if (File.Exists(upd)) File.Delete(upd);
                        else Log.Write("app-update.yml not present");
                    }
                }
            }
            catch (Exception ex)
            {
                Log.Write("install failed: " + ex);
                err = Installer.Friendly(ex);
            }
            if (err != null)
            {
                r.Fail = "OpenCode 没装上：" + err;
                ui.Step(4, StepState.Failed, r.Fail);
                Report("install", "", 0, Ms(t0), false, err);
                return false;
            }
            r.InstallOk = true;
            ui.Step(4, StepState.Done, "已安装 v" + CardConst.OcVersion);
            Report("install", "", 0, Ms(t0), true, "");
            return true;
        }

        // ---------------------------------------------------------------- step 5: account file, shortcut, launch
        static string ExpiryText(string iso)
        {
            DateTime d;
            if (!string.IsNullOrEmpty(iso) && DateTime.TryParse(iso, System.Globalization.CultureInfo.InvariantCulture,
                System.Globalization.DateTimeStyles.RoundtripKind, out d))
                return d.ToLocalTime().ToString("yyyy-MM-dd");
            return "见网站";
        }

        string AccountText(CardClaim c)
        {
            var sb = new StringBuilder();
            sb.Append("济川AI 账号信息（请妥善保存，不要发给别人）\r\n");
            sb.Append("==========================================\r\n\r\n");
            sb.Append("【网站账号】\r\n");
            sb.Append("登录地址：").Append(c.LoginUrl ?? "").Append("\r\n");
            sb.Append("账号：").Append(c.Login ?? "").Append("\r\n");
            sb.Append("密码：").Append(c.Password ?? "你已经修改过密码，请用你改过的密码").Append("\r\n\r\n");
            sb.Append("【这张卡】\r\n");
            sb.Append("规格：").Append(c.Spec ?? "").Append("\r\n");
            sb.Append("到期时间：").Append(ExpiryText(c.ExpiresAt)).Append("\r\n\r\n");
            sb.Append("【OpenCode 已经配好的内容】\r\n");
            sb.Append("接口地址：").Append(c.BaseUrl).Append("\r\n");
            sb.Append("密钥：").Append(c.ApiKey).Append("\r\n");
            sb.Append("默认型号：").Append(c.Model).Append("\r\n");
            sb.Append("（以上都已自动填进 OpenCode，平时不用自己输入。）\r\n\r\n");
            sb.Append("【界面是英文怎么切成中文】\r\n");
            sb.Append("打开 OpenCode，点左下角的设置（Settings），找到 Language，选「简体中文」。\r\n\r\n");
            sb.Append("【常见问题】\r\n");
            sb.Append("1. 续费或换新卡：点新卡发货消息里的一键安装链接，会自动换成新账号，旧账号到期为止。一次只用一张卡。\r\n");
            sb.Append("2. 换电脑：在新电脑上重新点你的一键安装链接，下载运行即可，还是同一个账号。\r\n");
            sb.Append("3. 想把多张卡合到一个账号：登录上面的网站，在「兑换」页手动兑换。\r\n\r\n");
            sb.Append("【遇到问题】\r\n");
            sb.Append("请联系你购买时的店铺客服，并告诉他上面的「账号」。不要把密码和密钥发给任何人。\r\n");
            return sb.ToString();
        }

        string WriteAccountFile(CardClaim c)
        {
            string text = AccountText(c);
            Directory.CreateDirectory(env.Desktop);
            string main = Path.Combine(env.Desktop, CardConst.AccountFileName);
            // An identical file from an earlier run is kept as is; a different one is never overwritten.
            foreach (var f in Directory.GetFiles(env.Desktop, "济川AI-账号信息*.txt"))
            {
                try { if (File.ReadAllText(f, Encoding.UTF8) == text) return f; } catch { }
            }
            string path = main;
            if (File.Exists(path))
                path = Path.Combine(env.Desktop, "济川AI-账号信息 (" + DateTime.Now.ToString("yyyyMMdd-HHmmss") + ").txt");
            File.WriteAllText(path, text, new UTF8Encoding(true));
            return path;
        }

        bool HasOpenCodeShortcut()
        {
            foreach (var dir in new[] { env.Desktop, env.StartMenu })
            {
                try
                {
                    if (Directory.Exists(dir) && Directory.GetFiles(dir, "OpenCode*.lnk", SearchOption.TopDirectoryOnly).Length > 0) return true;
                }
                catch { }
            }
            return false;
        }

        void StepFinish(CardResult r, CardClaim claim)
        {
            ui.Step(5, StepState.Running, "正在收尾…");
            var t0 = DateTime.Now;
            try { r.AccountFile = WriteAccountFile(claim); }
            catch (Exception ex) { Log.Write("account file failed: " + ex.Message); }
            try
            {
                if (!HasOpenCodeShortcut())
                    Shortcut.Create(Path.Combine(env.Desktop, "OpenCode.lnk"), r.OpenCodeExe, "", r.InstallDir, r.OpenCodeExe, "OpenCode · 济川AI");
            }
            catch (Exception ex) { Log.Write("shortcut failed: " + ex.Message); }
            try
            {
                if (env.Test) File.WriteAllText(Path.Combine(env.Home, "launched.txt"), r.OpenCodeExe, new UTF8Encoding(false));
                else Process.Start(new ProcessStartInfo(r.OpenCodeExe) { UseShellExecute = false, WorkingDirectory = r.InstallDir });
            }
            catch (Exception ex) { Log.Write("launch failed: " + ex.Message); }
            ui.Step(5, StepState.Done, r.AccountFile != null ? "账号信息已放到桌面" : "已完成");
            Report("done", "", 0, Ms(t0), true, "");
        }
    }
}
#endif
