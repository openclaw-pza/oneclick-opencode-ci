// Entry point and window of the one-click installer v2 (OpenCode). Compiled only with /define:CARD.
#if CARD
using System;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Text;
using System.Threading;
using System.Windows.Forms;

namespace JichuanInstaller
{
    static class CardApp
    {
        public static int Run(Env env)
        {
            // The pickup comes from our own file name only; there is no prompt. Test mode may inject one.
            string pickup = env.Test ? Environment.GetEnvironmentVariable("JC_INSTALLER_PICKUP") : null;
            if (string.IsNullOrEmpty(pickup)) pickup = Installer.CodeFromFileName(Application.ExecutablePath);

            // Headless run for automated tests: JC_INSTALLER_HEADLESS=1 prints step lines and exits.
            if (env.Test && Environment.GetEnvironmentVariable("JC_INSTALLER_HEADLESS") == "1")
            {
                // A winexe has no console; write UTF-8 straight to the redirected stdout handle.
                Console.SetOut(new StreamWriter(Console.OpenStandardOutput(), new UTF8Encoding(false)) { AutoFlush = true });
                var r = new CardInstaller(env, new ConsoleUi(), pickup).Run();
                Console.WriteLine("RESULT claim=" + r.ClaimOk + " problem=" + r.Problem + " env=" + r.EnvOk + " config=" + r.ConfigOk
                    + " rg=" + r.RgOk + " install=" + r.InstallOk + " stage=" + (r.FailStage ?? "-") + " dir=" + (r.InstallDir ?? "-"));
                Console.WriteLine("FAIL " + (r.Fail ?? "-"));
                Console.WriteLine("JSONC " + (r.JsoncNote ?? "-"));
                Console.WriteLine("ACCOUNTFILE " + (r.AccountFile ?? "-"));
                Console.WriteLine("SUMMARY " + CardForm.SummaryFor(r).Replace("\n", " "));
                Console.WriteLine("LOG " + Log.FilePath);
                return r.InstallOk ? 0 : 1;
            }

            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            Application.Run(new CardForm(env, pickup));
            return 0;
        }
    }

    class CardForm : Form, IUi
    {
        static readonly string[] StepTitles = { "领取你的配置", "检查电脑", "写入配置", "下载 OpenCode", "安装 OpenCode", "收尾" };

        readonly Env env;
        readonly string pickup;
        readonly Label title;
        readonly Label sub;
        readonly Label[] marks = new Label[6];
        readonly Label[] details = new Label[6];
        readonly ProgressBar bar;
        readonly Label summary;
        readonly Button openButton;
        readonly Button closeButton;
        bool running;
        CardResult result;

        public CardForm(Env env, string pickup)
        {
            this.env = env;
            this.pickup = pickup;
            AutoScaleDimensions = new SizeF(96F, 96F);
            Text = "济川AI · OpenCode 一键安装";
            Font = new Font("Microsoft YaHei UI", 10F);
            FormBorderStyle = FormBorderStyle.FixedDialog;
            MaximizeBox = false;
            StartPosition = FormStartPosition.CenterScreen;
            BackColor = Color.White;
            ClientSize = new Size(560, 540);
            try { Icon = Icon.ExtractAssociatedIcon(Application.ExecutablePath); } catch { }

            title = new Label { Text = "正在为你安装 OpenCode", Font = new Font("Microsoft YaHei UI", 16F, FontStyle.Bold), Location = new Point(32, 24), AutoSize = true };
            Controls.Add(title);
            sub = new Label
            {
                Text = "全程自动，不用做任何选择。会下载约 270MB，请保持联网，大约 5～15 分钟。",
                ForeColor = Color.FromArgb(110, 110, 115), Location = new Point(34, 64), Size = new Size(492, 24), AutoEllipsis = true
            };
            Controls.Add(sub);

            for (int i = 0; i < 6; i++)
            {
                int y = 104 + i * 44;
                marks[i] = new Label { Text = "○", Location = new Point(34, y), Size = new Size(26, 26), ForeColor = Color.Silver, Font = new Font("Segoe UI Symbol", 12F) };
                var name = new Label { Text = StepTitles[i], Location = new Point(64, y + 2), AutoSize = true, Font = new Font("Microsoft YaHei UI", 10.5F, FontStyle.Bold) };
                details[i] = new Label { Text = "", Location = new Point(200, y + 3), Size = new Size(330, 40), ForeColor = Color.FromArgb(110, 110, 115) };
                Controls.Add(marks[i]);
                Controls.Add(name);
                Controls.Add(details[i]);
            }

            bar = new ProgressBar { Location = new Point(34, 380), Size = new Size(492, 8), Style = ProgressBarStyle.Marquee, MarqueeAnimationSpeed = 30 };
            Controls.Add(bar);
            summary = new Label { Text = "", Location = new Point(34, 396), Size = new Size(492, 90) };
            Controls.Add(summary);

            openButton = new Button { Text = "打开 OpenCode", Location = new Point(286, 492), Size = new Size(140, 34), Visible = false };
            openButton.Click += delegate { OpenApp(); };
            Controls.Add(openButton);
            closeButton = new Button { Text = "关闭", Location = new Point(436, 492), Size = new Size(90, 34), Enabled = false };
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
                CardResult r;
                try { r = new CardInstaller(env, this, pickup).Run(); }
                catch (Exception ex)
                {
                    Log.Write("fatal: " + ex);
                    r = new CardResult { Fail = Installer.Friendly(ex), FailStage = "fatal" };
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

        public static string TitleFor(CardResult r)
        {
            if (r.InstallOk) return "装好了，可以用了";
            if (r.ClaimOk) return "没装成功";
            if (r.Problem == CardProblem.NoPickup) return "安装包的文件名不对";
            return "这张卡没能开通";
        }

        // What the buyer should do next, specific to what went wrong. Must fit in four lines.
        public static string SummaryFor(CardResult r)
        {
            if (r.InstallOk)
                return "OpenCode 已经打开，直接在输入框里说你要做什么就行。\n账号、密码和密钥已存到桌面「济川AI-账号信息.txt」。"
                    + (r.JsoncNote != null ? "\n" + r.JsoncNote + "。" : "");
            if (!r.ClaimOk)
            {
                switch (r.Problem)
                {
                    case CardProblem.NoPickup:
                        return "文件名里缺少领取号（可能被下载工具改了名）。\n请回到下载页重新下载，用浏览器直接下载，不要改文件名。";
                    case CardProblem.NotFound:
                        return "这个领取号无效或已过期（72 小时内有效）。\n请回到下载页重新下载一次，再运行新下载的文件。";
                    case CardProblem.Refunded:
                    case CardProblem.AccountDisabled:
                    case CardProblem.UsedElsewhere:
                    case CardProblem.Unsupported:
                        return ProblemTextSafe(r) + "。\n如有疑问，请联系你购买时的店铺客服。";
                    case CardProblem.TooMany:
                        return "操作太频繁了。请过一分钟，再双击运行一次这个安装包。";
                    case CardProblem.BadConfig:
                        return "服务器返回的配置不对。请把这个窗口截图发给客服。";
                    default:
                        return "连不上济川AI服务器。请检查网络后，再双击运行一次这个安装包。\n还不行的话，请把这个窗口截图发给客服。";
                }
            }
            return (r.Fail ?? "没装上") + "。\n配置已经写好，已装好的部分重新运行会自动跳过。请换个网络（比如手机热点）后再双击运行一次。\n还不行的话，请把这个窗口截图发给客服。";
        }

        static string ProblemTextSafe(CardResult r) { return CardInstaller.ProblemText(r.Problem); }

        void Finish(CardResult r)
        {
            running = false;
            result = r;
            bar.Style = ProgressBarStyle.Continuous;
            bar.Value = 100;
            closeButton.Enabled = true;
            title.Text = TitleFor(r);
            summary.Text = SummaryFor(r);
            sub.Text = r.InstallOk ? "" : "安装记录：" + (Log.FilePath ?? "（无）");
            if (r.InstallOk)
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

        void OpenApp()
        {
            try
            {
                if (result != null && result.OpenCodeExe != null && File.Exists(result.OpenCodeExe))
                    Process.Start(new ProcessStartInfo(result.OpenCodeExe) { UseShellExecute = false, WorkingDirectory = result.InstallDir });
                Close();
            }
            catch (Exception ex)
            {
                Log.Write("open app failed: " + ex.Message);
                MessageBox.Show(this, "没能自动打开。请直接双击桌面上的「OpenCode」。", "济川AI");
            }
        }
    }
}
#endif
