// Window + entry point. The install starts by itself as soon as the window shows.
using System;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Threading;
using System.Windows.Forms;

namespace JichuanInstaller
{
    static class Program
    {
        [STAThread]
        static int Main()
        {
            bool first;
            // A slow start or the SmartScreen prompt makes people double-click again; two runs would race on one code.
#if CARD
            using (var mutex = new Mutex(true, @"Local\JichuanOpenCodeInstaller", out first))
#else
            using (var mutex = new Mutex(true, @"Local\JichuanClaudeInstaller", out first))
#endif
            {
                if (!first)
                {
                    MessageBox.Show("安装程序已经在运行了，请在任务栏里找到它的窗口。", "济川AI");
                    return 0;
                }
                return Run();
            }
        }

        static int Run()
        {
            Log.Init();
            Net.EnableTls();
            var env = Env.Load();
#if CARD
            return CardApp.Run(env);
#else
            string code = env.Test ? Environment.GetEnvironmentVariable("JC_INSTALLER_CODE") : null;
            if (string.IsNullOrEmpty(code)) code = Installer.CodeFromFileName(Application.ExecutablePath);

            // Headless run for automated tests: JC_INSTALLER_HEADLESS=1 prints step lines and exits.
            if (env.Test && Environment.GetEnvironmentVariable("JC_INSTALLER_HEADLESS") == "1")
            {
                // A winexe has no console; write UTF-8 straight to the redirected stdout handle.
                Console.SetOut(new StreamWriter(Console.OpenStandardOutput(), new System.Text.UTF8Encoding(false)) { AutoFlush = true });
                var r = new Installer(env, new ConsoleUi(), code).Run();
                Console.WriteLine("RESULT config=" + r.ConfigOk + " claude=" + r.ClaudeOk + " ccs=" + r.CcsOk + " shortcut=" + (r.ShortcutPath ?? "-") + " problem=" + r.Problem);
                Console.WriteLine("CONFIG_NOTE " + r.ConfigNote);
                Console.WriteLine("SUMMARY " + MainForm.SummaryFor(r).Replace("\n", " "));
                Console.WriteLine("LOG " + Log.FilePath);
                return r.ClaudeOk ? 0 : 1;
            }

            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);

            var v = Environment.OSVersion.Version;
            if (v.Major < 10)
            {
                MessageBox.Show("这台电脑的系统太旧了。Claude Code 需要 Windows 10 或 Windows 11（64 位）。", "济川AI", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                return 1;
            }
            if (code == null && !env.Test)
            {
                code = CodeDialog.Ask();
            }
            Application.Run(new MainForm(env, code));
            return 0;
#endif
        }
    }

    class ConsoleUi : IUi
    {
        public void Step(int index, StepState state, string detail)
        {
            if (state != StepState.Running) Console.WriteLine("STEP " + index + " " + state + " " + detail);
        }
        public void Progress(int percent) { }
    }

#if !CARD
    // Shown only when the file name carries no code (a download manager renamed the file, or the customer did).
    class CodeDialog : Form
    {
        readonly TextBox box;
        readonly Label error;
        string result;

        CodeDialog()
        {
            AutoScaleDimensions = new SizeF(96F, 96F);
            Text = "济川AI · Claude Code 一键安装";
            Font = new Font("Microsoft YaHei UI", 10F);
            FormBorderStyle = FormBorderStyle.FixedDialog;
            MaximizeBox = false;
            MinimizeBox = false;
            StartPosition = FormStartPosition.CenterScreen;
            BackColor = Color.White;
            ClientSize = new Size(500, 230);
            Controls.Add(new Label
            {
                Text = "没在文件名里找到提取码。\n请在济川AI网站下载完成的提示里复制提取码，粘贴到下面。\n找不到也没关系，点「跳过」先把软件装上。",
                Location = new Point(24, 20),
                Size = new Size(452, 72)
            });
            box = new TextBox { Location = new Point(24, 100), Size = new Size(452, 28), Font = new Font("Consolas", 12F) };
            Controls.Add(box);
            error = new Label { Location = new Point(24, 134), Size = new Size(452, 24), ForeColor = Color.FromArgb(217, 48, 37) };
            Controls.Add(error);
            var ok = new Button { Text = "继续安装", Location = new Point(276, 176), Size = new Size(110, 34) };
            ok.Click += delegate
            {
                string c = Installer.NormalizeCode(box.Text);
                if (c == null) { error.Text = "提取码是 20 位字母和数字，请检查有没有复制完整。"; return; }
                result = c;
                Close();
            };
            var skip = new Button { Text = "跳过", Location = new Point(396, 176), Size = new Size(80, 34) };
            skip.Click += delegate { result = null; Close(); };
            Controls.Add(ok);
            Controls.Add(skip);
            AcceptButton = ok;
            AutoScaleMode = AutoScaleMode.Dpi;
        }

        public static string Ask()
        {
            using (var d = new CodeDialog())
            {
                d.ShowDialog();
                return d.result;
            }
        }
    }

    class MainForm : Form, IUi
    {
        static readonly string[] StepTitles = { "领取密钥配置", "安装 Claude Code", "安装 CC Switch", "创建桌面图标" };

        readonly Env env;
        readonly string code;
        readonly Label title;
        readonly Label sub;
        readonly Label[] marks = new Label[4];
        readonly Label[] details = new Label[4];
        readonly ProgressBar bar;
        readonly Label summary;
        readonly Button openButton;
        readonly Button closeButton;
        bool running;
        InstallResult result;

        public MainForm(Env env, string code)
        {
            this.env = env;
            this.code = code;
            AutoScaleDimensions = new SizeF(96F, 96F);
            Text = "济川AI · Claude Code 一键安装";
            Font = new Font("Microsoft YaHei UI", 10F);
            FormBorderStyle = FormBorderStyle.FixedDialog;
            MaximizeBox = false;
            StartPosition = FormStartPosition.CenterScreen;
            BackColor = Color.White;
            ClientSize = new Size(560, 450);
            try { Icon = Icon.ExtractAssociatedIcon(Application.ExecutablePath); } catch { }

            title = new Label
            {
                Text = "正在为你安装 Claude Code",
                Font = new Font("Microsoft YaHei UI", 16F, FontStyle.Bold),
                Location = new Point(32, 24),
                AutoSize = true
            };
            Controls.Add(title);
            sub = new Label
            {
                Text = "全程自动，不用做任何选择。大约 2～10 分钟，取决于网速。",
                ForeColor = Color.FromArgb(110, 110, 115),
                Location = new Point(34, 64),
                Size = new Size(492, 24),
                AutoEllipsis = true
            };
            Controls.Add(sub);

            for (int i = 0; i < 4; i++)
            {
                int y = 108 + i * 44;
                marks[i] = new Label { Text = "○", Location = new Point(34, y), Size = new Size(26, 26), ForeColor = Color.Silver, Font = new Font("Segoe UI Symbol", 12F) };
                var name = new Label { Text = StepTitles[i], Location = new Point(64, y + 2), AutoSize = true, Font = new Font("Microsoft YaHei UI", 10.5F, FontStyle.Bold) };
                details[i] = new Label { Text = "", Location = new Point(200, y + 3), Size = new Size(330, 40), ForeColor = Color.FromArgb(110, 110, 115) };
                Controls.Add(marks[i]);
                Controls.Add(name);
                Controls.Add(details[i]);
            }

            bar = new ProgressBar { Location = new Point(34, 290), Size = new Size(492, 8), Style = ProgressBarStyle.Marquee, MarqueeAnimationSpeed = 30 };
            Controls.Add(bar);

            summary = new Label { Text = "", Location = new Point(34, 306), Size = new Size(492, 88) };
            Controls.Add(summary);

            openButton = new Button { Text = "打开 Claude Code", Location = new Point(286, 402), Size = new Size(140, 34), Visible = false };
            openButton.Click += delegate { OpenClaude(); };
            Controls.Add(openButton);
            closeButton = new Button { Text = "关闭", Location = new Point(436, 402), Size = new Size(90, 34), Enabled = false };
            closeButton.Click += delegate { Close(); };
            Controls.Add(closeButton);

            AutoScaleMode = AutoScaleMode.Dpi;
            if (env.Test && !string.IsNullOrEmpty(Environment.GetEnvironmentVariable("JC_INSTALLER_SNAPSHOT")))
            {
                // Off-screen so a test run never pops up on the desktop.
                StartPosition = FormStartPosition.Manual;
                Location = new Point(-4000, -4000);
                ShowInTaskbar = false;
            }
            Shown += delegate { Start(); };
            FormClosing += OnClosingForm;
        }

        void OnClosingForm(object sender, FormClosingEventArgs e)
        {
            if (!running) return;
            var ans = MessageBox.Show(this, "还在安装中，现在关掉需要重新运行安装包。确定要关闭吗？", "济川AI", MessageBoxButtons.YesNo, MessageBoxIcon.Warning);
            if (ans != DialogResult.Yes) e.Cancel = true;
            else Environment.Exit(1);
        }

        void Start()
        {
            running = true;
            var t = new Thread(delegate()
            {
                InstallResult r;
                try { r = new Installer(env, this, code).Run(); }
                catch (Exception ex)
                {
                    Log.Write("fatal: " + ex);
                    r = new InstallResult { ClaudeNote = Installer.Friendly(ex) };
                }
                BeginInvoke((MethodInvoker)delegate { Finish(r); });
            });
            t.IsBackground = true;
            t.Start();
        }

        public void Step(int index, StepState state, string detail)
        {
            BeginInvoke((MethodInvoker)delegate
            {
                switch (state)
                {
                    case StepState.Running: marks[index].Text = "●"; marks[index].ForeColor = Color.FromArgb(0, 113, 227); break;
                    case StepState.Done: marks[index].Text = "✓"; marks[index].ForeColor = Color.FromArgb(52, 168, 83); break;
                    case StepState.Warn: marks[index].Text = "!"; marks[index].ForeColor = Color.FromArgb(230, 140, 0); break;
                    case StepState.Failed: marks[index].Text = "✗"; marks[index].ForeColor = Color.FromArgb(217, 48, 37); break;
                }
                details[index].Text = detail ?? "";
            });
        }

        public void Progress(int percent)
        {
            BeginInvoke((MethodInvoker)delegate
            {
                if (percent < 0) { bar.Style = ProgressBarStyle.Marquee; return; }
                bar.Style = ProgressBarStyle.Continuous;
                bar.Value = Math.Max(0, Math.Min(100, percent));
            });
        }

        public static string TitleFor(InstallResult r)
        {
            if (r.ClaudeOk && r.ConfigOk) return "装好了，可以用了";
            if (r.ClaudeOk) return "Claude Code 装好了，还差密钥";
            return "没装成功";
        }

        // What the customer should do next, specific to what went wrong. Must fit in four lines.
        public static string SummaryFor(InstallResult r)
        {
            if (r.ClaudeOk && r.ConfigOk)
                return "以后双击桌面上的「" + Installer.ShortcutName + "」就能开始用。\n现在也可以直接点下面的「打开 Claude Code」。";
            if (!r.ClaudeOk)
                return "Claude Code " + (r.ClaudeNote ?? "没装上") + "。\n请换个网络（比如手机热点）后，再双击运行一次这个安装包。\n还不行的话，请把这个窗口截图发给客服。";
            string redo = "请回到济川AI网站「API 密钥」页，在这把密钥那一行重新点「一键安装」，下载后再运行（很快，已装好的会跳过）。";
            switch (r.Problem)
            {
                case ConfigProblem.NoCode:
                    return "没有提取码，所以密钥没配上。\n" + redo;
                case ConfigProblem.CodeUsed:
                    return "提取码已经用过或过期了（下载后 10 分钟内有效，只能用一次）。\n" + redo;
                case ConfigProblem.KeyUnusable:
                    return "这把密钥已停用、到期或额度用完了。\n请先在济川AI网站启用或充值（或换一把密钥），再点「一键安装」重新下载运行。";
                case ConfigProblem.TooMany:
                    return "操作太频繁了。请过一分钟，再双击运行一次这个安装包。";
                case ConfigProblem.ServerDown:
                case ConfigProblem.Offline:
                    return "连不上济川AI服务器。请检查网络后，再双击运行一次这个安装包（下载后 10 分钟内有效）。\n还不行的话，请把这个窗口截图发给客服。";
                default:
                    return (r.ConfigNote ?? "密钥没配上") + "。\n请把这个窗口截图发给客服。";
            }
        }

        void Finish(InstallResult r)
        {
            running = false;
            result = r;
            bar.Style = ProgressBarStyle.Continuous;
            bar.Value = 100;
            closeButton.Enabled = true;
            title.Text = TitleFor(r);
            summary.Text = SummaryFor(r);
            sub.Text = r.ClaudeOk && r.ConfigOk ? "" : "安装记录：" + (Log.FilePath ?? "（无）");
            if (r.ClaudeOk && r.ConfigOk)
            {
                openButton.Visible = true;
                AcceptButton = openButton;
                openButton.Focus();
            }
            // Test mode only: render the finished window to a PNG instead of screen-capturing.
            string snap = env.Test ? Environment.GetEnvironmentVariable("JC_INSTALLER_SNAPSHOT") : null;
            if (!string.IsNullOrEmpty(snap))
            {
                using (var bmp = new Bitmap(Width, Height))
                {
                    DrawToBitmap(bmp, new Rectangle(0, 0, Width, Height));
                    bmp.Save(snap, System.Drawing.Imaging.ImageFormat.Png);
                }
                Close();
            }
        }

        void OpenClaude()
        {
            try
            {
                if (result != null && result.ShortcutPath != null && File.Exists(result.ShortcutPath))
                    Process.Start(new ProcessStartInfo(result.ShortcutPath) { UseShellExecute = true });
                Close();
            }
            catch (Exception ex)
            {
                Log.Write("open shortcut failed: " + ex.Message);
                MessageBox.Show(this, "没能自动打开。请直接双击桌面上的「" + Installer.ShortcutName + "」。", "济川AI");
            }
        }
    }
#endif
}
