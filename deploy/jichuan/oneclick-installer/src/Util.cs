// Shared helpers: logging, HTTP download, hashes, Authenticode, tar.gz, JSON.
// C# 5 only (compiled by the csc.exe that ships with .NET Framework 4.x on every Win10/11).
using System;
using System.Collections;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.IO.Compression;
using System.Net;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using System.Web.Script.Serialization;

namespace JichuanInstaller
{
    static class Log
    {
        static readonly object Gate = new object();
        public static string FilePath;

        public static void Init()
        {
            try
            {
                FilePath = Path.Combine(Path.GetTempPath(), "jichuan-installer-" + DateTime.Now.ToString("yyyyMMdd-HHmmss") + ".log");
            }
            catch { FilePath = null; }
        }

        // Never pass secrets here: the log stays on the customer's disk and may be sent to support.
        public static void Write(string line)
        {
            if (FilePath == null) return;
            lock (Gate)
            {
                try { File.AppendAllText(FilePath, DateTime.Now.ToString("HH:mm:ss ") + line + "\r\n", new UTF8Encoding(false)); }
                catch { }
            }
        }
    }

    class HttpFailure : Exception
    {
        public readonly int Status;
        public readonly string Body;
        public HttpFailure(int status, string body, string message) : base(message) { Status = status; Body = body; }
    }

    static class Net
    {
        public static void EnableTls()
        {
            // 3072 = Tls12, 12288 = Tls13. Only ask for Tls13 where Schannel supports it (build >= 20348);
            // on older Windows 10 the extra flag can break the handshake for every request.
            var p = (SecurityProtocolType)3072;
            var v = Environment.OSVersion.Version; // real version: the manifest declares Win10 compatibility
            if (v.Major >= 10 && v.Build >= 20348) p |= (SecurityProtocolType)12288;
            try { ServicePointManager.SecurityProtocol = p; }
            catch { ServicePointManager.SecurityProtocol = (SecurityProtocolType)3072; }
        }

        internal static HttpWebRequest NewRequest(string url, string method, int timeoutMs, bool direct)
        {
            var req = (HttpWebRequest)WebRequest.Create(url);
            req.Method = method;
#if CARD
            req.UserAgent = "jichuan-oneclick-setup/2.0";
#else
            req.UserAgent = "jichuan-claude-installer/1.1";
#endif
            req.Timeout = timeoutMs;
            req.ReadWriteTimeout = timeoutMs;
            req.AutomaticDecompression = DecompressionMethods.GZip | DecompressionMethods.Deflate;
            // Default: the Windows system proxy (WebRequest.DefaultWebProxy). direct = bypass it.
            if (direct) req.Proxy = null;
            return req;
        }

        // A proxy app that was closed but left the system proxy on makes every request fail;
        // retry once without the proxy before giving up.
        internal static bool ProxyLooksDead(WebException ex, string url)
        {
            if (ex.Status != WebExceptionStatus.ConnectFailure && ex.Status != WebExceptionStatus.ProxyNameResolutionFailure
                && ex.Status != WebExceptionStatus.ConnectionClosed && ex.Status != WebExceptionStatus.ReceiveFailure)
                return false;
            try
            {
                var uri = new Uri(url);
                var proxy = WebRequest.DefaultWebProxy;
                return proxy != null && !proxy.IsBypassed(uri) && proxy.GetProxy(uri) != uri;
            }
            catch { return false; }
        }

        public static string GetString(string url, int timeoutMs)
        {
            return WithProxyFallback(url, delegate(bool direct) { return Send(NewRequest(url, "GET", timeoutMs, direct), null); });
        }

        public static string PostJson(string url, string json, int timeoutMs)
        {
            return WithProxyFallback(url, delegate(bool direct)
            {
                var req = NewRequest(url, "POST", timeoutMs, direct);
                req.ContentType = "application/json";
                return Send(req, Encoding.UTF8.GetBytes(json));
            });
        }

        delegate T Attempt<T>(bool direct);

        static T WithProxyFallback<T>(string url, Attempt<T> attempt)
        {
            try { return attempt(false); }
            catch (WebException ex)
            {
                if (!ProxyLooksDead(ex, url)) throw;
                Log.Write("proxy unreachable (" + ex.Status + "), retrying direct: " + new Uri(url).Host);
                return attempt(true);
            }
        }

        static string Send(HttpWebRequest req, byte[] body)
        {
            try
            {
                if (body != null)
                {
                    req.ContentLength = body.Length;
                    using (var s = req.GetRequestStream()) s.Write(body, 0, body.Length);
                }
                using (var resp = (HttpWebResponse)req.GetResponse())
                using (var r = new StreamReader(resp.GetResponseStream(), Encoding.UTF8))
                    return r.ReadToEnd();
            }
            catch (WebException ex)
            {
                var resp = ex.Response as HttpWebResponse;
                if (resp == null) throw;
                string text = "";
                try { using (var r = new StreamReader(resp.GetResponseStream(), Encoding.UTF8)) text = r.ReadToEnd(); }
                catch { }
                throw new HttpFailure((int)resp.StatusCode, text, "HTTP " + (int)resp.StatusCode);
            }
        }

        public delegate void ProgressFn(long done, long total);

        public static void Download(string url, string dest, ProgressFn progress)
        {
            WithProxyFallback(url, delegate(bool direct) { DownloadOnce(url, dest, progress, direct); return 0; });
        }

        static void DownloadOnce(string url, string dest, ProgressFn progress, bool direct)
        {
            var req = NewRequest(url, "GET", 60000, direct);
            req.AutomaticDecompression = DecompressionMethods.None;
            using (var resp = (HttpWebResponse)req.GetResponse())
            using (var src = resp.GetResponseStream())
            using (var dst = new FileStream(dest, FileMode.Create, FileAccess.Write))
            {
                long total = resp.ContentLength;
                long done = 0;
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
                if (total > 0 && done != total) throw new IOException("download truncated");
                if (progress != null) progress(done, total);
            }
        }
    }

    static class Hash
    {
        public static string Sha256Hex(string path)
        {
            using (var h = SHA256.Create())
            using (var f = File.OpenRead(path))
                return BitConverter.ToString(h.ComputeHash(f)).Replace("-", "").ToLowerInvariant();
        }

        public static string Sha512Base64(string path)
        {
            using (var h = SHA512.Create())
            using (var f = File.OpenRead(path))
                return Convert.ToBase64String(h.ComputeHash(f));
        }
    }

    static class Signature
    {
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        struct WINTRUST_FILE_INFO
        {
            public uint cbStruct;
            public string pcwszFilePath;
            public IntPtr hFile;
            public IntPtr pgKnownSubject;
        }

        [StructLayout(LayoutKind.Sequential)]
        struct WINTRUST_DATA
        {
            public uint cbStruct;
            public IntPtr pPolicyCallbackData;
            public IntPtr pSIPClientData;
            public uint dwUIChoice;
            public uint fdwRevocationChecks;
            public uint dwUnionChoice;
            public IntPtr pFile;
            public uint dwStateAction;
            public IntPtr hWVTStateData;
            public IntPtr pwszURLReference;
            public uint dwProvFlags;
            public uint dwUIContext;
            public IntPtr pSignatureSettings;
        }

        [DllImport("wintrust.dll", CharSet = CharSet.Unicode)]
        static extern int WinVerifyTrust(IntPtr hwnd, ref Guid action, ref WINTRUST_DATA data);

        static readonly Guid GenericVerifyV2 = new Guid("00AAC56B-CD44-11d0-8CC2-00C04FC295EE");

        // Valid Authenticode chain AND the leaf certificate belongs to the expected organisation.
        // Revocation is not checked online: customers behind the GFW often cannot reach the CRL hosts.
        public static bool IsSignedBy(string path, string organisation)
        {
            var fileInfo = new WINTRUST_FILE_INFO();
            fileInfo.cbStruct = (uint)Marshal.SizeOf(typeof(WINTRUST_FILE_INFO));
            fileInfo.pcwszFilePath = path;
            IntPtr pFile = Marshal.AllocHGlobal(Marshal.SizeOf(typeof(WINTRUST_FILE_INFO)));
            try
            {
                Marshal.StructureToPtr(fileInfo, pFile, false);
                var data = new WINTRUST_DATA();
                data.cbStruct = (uint)Marshal.SizeOf(typeof(WINTRUST_DATA));
                data.dwUIChoice = 2;            // WTD_UI_NONE
                data.fdwRevocationChecks = 0;   // WTD_REVOKE_NONE
                data.dwUnionChoice = 1;         // WTD_CHOICE_FILE
                data.pFile = pFile;
                data.dwProvFlags = 0x00000040;  // WTD_CACHE_ONLY_URL_RETRIEVAL
                var action = GenericVerifyV2;
                int rc = WinVerifyTrust(IntPtr.Zero, ref action, ref data);
                if (rc == unchecked((int)0x800B0109) || rc == unchecked((int)0x800B010A))
                {
                    // UNTRUSTEDROOT / CHAINING: a fresh PC may not have cached the DigiCert root yet.
                    // Let CryptoAPI fetch it once; revocation checking stays off.
                    data.dwProvFlags = 0;
                    rc = WinVerifyTrust(IntPtr.Zero, ref action, ref data);
                }
                if (rc != 0)
                {
                    Log.Write("WinVerifyTrust rc=0x" + rc.ToString("X8") + " " + Path.GetFileName(path));
                    return false;
                }
            }
            finally { Marshal.FreeHGlobal(pFile); }

            try
            {
                var cert = X509Certificate.CreateFromSignedFile(path);
                string subject = cert.Subject ?? "";
                bool ok = subject.Contains("O=\"" + organisation + "\"") || subject.Contains("O=" + organisation + ",") || subject.EndsWith("O=" + organisation);
                if (!ok) Log.Write("unexpected signer: " + subject);
                return ok;
            }
            catch (Exception ex)
            {
                Log.Write("signer read failed: " + ex.Message);
                return false;
            }
        }
    }

    static class TarGz
    {
        // Extracts one entry (e.g. "package/claude.exe") from an npm tarball.
        public static bool ExtractEntry(string tgzPath, string entryName, string dest)
        {
            using (var f = File.OpenRead(tgzPath))
            using (var gz = new GZipStream(f, CompressionMode.Decompress))
            {
                var header = new byte[512];
                string paxPath = null;
                while (ReadFull(gz, header, 512))
                {
                    bool empty = true;
                    for (int i = 0; i < 512; i++) { if (header[i] != 0) { empty = false; break; } }
                    if (empty) return false;

                    string name = CString(header, 0, 100);
                    string prefix = CString(header, 345, 155);
                    if (prefix.Length > 0) name = prefix + "/" + name;
                    long size = ParseOctal(header, 124, 12);
                    char type = (char)header[156];

                    if (type == 'x')
                    {
                        var pax = new byte[size];
                        if (!ReadFull(gz, pax, (int)size)) return false;
                        SkipPadding(gz, size);
                        paxPath = PaxValue(Encoding.UTF8.GetString(pax), "path");
                        continue;
                    }
                    if (paxPath != null) { name = paxPath; paxPath = null; }

                    if ((type == '0' || type == '\0') && name == entryName)
                    {
                        using (var dst = new FileStream(dest, FileMode.Create, FileAccess.Write))
                        {
                            Copy(gz, dst, size);
                        }
                        return true;
                    }
                    Copy(gz, Stream.Null, size);
                    SkipPadding(gz, size);
                }
            }
            return false;
        }

        static string PaxValue(string text, string key)
        {
            foreach (var line in text.Split('\n'))
            {
                int sp = line.IndexOf(' ');
                if (sp < 0) continue;
                string kv = line.Substring(sp + 1);
                if (kv.StartsWith(key + "=")) return kv.Substring(key.Length + 1);
            }
            return null;
        }

        static void SkipPadding(Stream s, long size)
        {
            long pad = (512 - (size % 512)) % 512;
            if (pad > 0) Copy(s, Stream.Null, pad);
        }

        static void Copy(Stream src, Stream dst, long count)
        {
            var buf = new byte[1 << 16];
            while (count > 0)
            {
                int n = src.Read(buf, 0, (int)Math.Min(buf.Length, count));
                if (n <= 0) throw new EndOfStreamException("tar truncated");
                dst.Write(buf, 0, n);
                count -= n;
            }
        }

        static bool ReadFull(Stream s, byte[] buf, int count)
        {
            int off = 0;
            while (off < count)
            {
                int n = s.Read(buf, off, count - off);
                if (n <= 0) return false;
                off += n;
            }
            return true;
        }

        static string CString(byte[] b, int off, int len)
        {
            int end = off;
            while (end < off + len && b[end] != 0) end++;
            return Encoding.UTF8.GetString(b, off, end - off);
        }

        static long ParseOctal(byte[] b, int off, int len)
        {
            long v = 0;
            for (int i = off; i < off + len; i++)
            {
                byte c = b[i];
                if (c == 0 || c == (byte)' ') { if (v > 0) break; continue; }
                if (c < (byte)'0' || c > (byte)'7') break;
                v = v * 8 + (c - (byte)'0');
            }
            return v;
        }
    }

    static class Json
    {
        static JavaScriptSerializer NewSerializer()
        {
            var s = new JavaScriptSerializer();
            s.MaxJsonLength = int.MaxValue;
            s.RecursionLimit = 512;
            return s;
        }

        public static object Parse(string text)
        {
            return NewSerializer().DeserializeObject(text);
        }

        public static Dictionary<string, object> ParseObject(string text)
        {
            return Parse(text) as Dictionary<string, object>;
        }

        public static string Pretty(object value)
        {
            var sb = new StringBuilder();
            Write(sb, value, 0);
            sb.Append('\n');
            return sb.ToString();
        }

        static void Indent(StringBuilder sb, int level) { sb.Append(' ', level * 2); }

        static void Write(StringBuilder sb, object v, int level)
        {
            if (v == null) { sb.Append("null"); return; }
            var dict = v as IDictionary<string, object>;
            if (dict != null)
            {
                if (dict.Count == 0) { sb.Append("{}"); return; }
                sb.Append("{\n");
                int i = 0;
                foreach (var kv in dict)
                {
                    Indent(sb, level + 1);
                    WriteString(sb, kv.Key);
                    sb.Append(": ");
                    Write(sb, kv.Value, level + 1);
                    if (++i < dict.Count) sb.Append(',');
                    sb.Append('\n');
                }
                Indent(sb, level);
                sb.Append('}');
                return;
            }
            string str = v as string;
            if (str != null) { WriteString(sb, str); return; }
            if (v is bool) { sb.Append((bool)v ? "true" : "false"); return; }
            // JavaScriptSerializer turns "\/Date(ms)\/" strings into DateTime; write them back the same way.
            if (v is DateTime)
            {
                long ms = (long)(((DateTime)v).ToUniversalTime() - new DateTime(1970, 1, 1, 0, 0, 0, DateTimeKind.Utc)).TotalMilliseconds;
                sb.Append("\"\\/Date(").Append(ms.ToString(CultureInfo.InvariantCulture)).Append(")\\/\"");
                return;
            }
            var list = v as IList;
            if (list != null)
            {
                if (list.Count == 0) { sb.Append("[]"); return; }
                sb.Append("[\n");
                for (int i = 0; i < list.Count; i++)
                {
                    Indent(sb, level + 1);
                    Write(sb, list[i], level + 1);
                    if (i < list.Count - 1) sb.Append(',');
                    sb.Append('\n');
                }
                Indent(sb, level);
                sb.Append(']');
                return;
            }
            var f = v as IFormattable;
            if (f != null) { sb.Append(f.ToString(null, CultureInfo.InvariantCulture)); return; }
            WriteString(sb, v.ToString());
        }

        public static void WriteString(StringBuilder sb, string s)
        {
            sb.Append('"');
            foreach (char c in s)
            {
                switch (c)
                {
                    case '"': sb.Append("\\\""); break;
                    case '\\': sb.Append("\\\\"); break;
                    case '\n': sb.Append("\\n"); break;
                    case '\r': sb.Append("\\r"); break;
                    case '\t': sb.Append("\\t"); break;
                    case '\b': sb.Append("\\b"); break;
                    case '\f': sb.Append("\\f"); break;
                    default:
                        if (c < 0x20) sb.Append("\\u").Append(((int)c).ToString("x4"));
                        else sb.Append(c);
                        break;
                }
            }
            sb.Append('"');
        }

        public static string Quote(string s)
        {
            var sb = new StringBuilder();
            WriteString(sb, s);
            return sb.ToString();
        }
    }
}
