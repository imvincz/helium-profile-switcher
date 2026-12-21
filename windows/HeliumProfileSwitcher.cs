// Helium Profile Switcher
//
// Keeps one Helium window on screen and swaps profiles in place: the window of the
// profile you switch to takes the exact position and size of the current one, and
// the current one is hidden (off the taskbar too). Also catches Helium's own
// "open profile" windows and folds them into the same spot.
//
// It never touches Helium's files or process: it only reads which profile a window
// belongs to (the --profile-directory in the window's relaunch command, which
// Chromium sets on every browser window) and moves/hides windows. Helium updates
// can't break it, and it can't break Helium.
//
// Build + install: windows/install.ps1 (uses the C# compiler that ships with Windows' .NET Framework 4.x).
// `HeliumProfileSwitcher.exe --quit` asks a running copy to exit cleanly.

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Web.Script.Serialization;
using System.Windows.Forms;
using Microsoft.Win32;

[assembly: AssemblyTitle("Helium Profile Switcher")]
[assembly: AssemblyProduct("Helium Profile Switcher")]
[assembly: AssemblyVersion("1.0.0.0")]

namespace HeliumProfileSwitcher
{
    static class Program
    {
        const string InstanceName = @"Local\HeliumProfileSwitcher";
        const string QuitEventName = @"Local\HeliumProfileSwitcher.Quit";

        [STAThread]
        static void Main(string[] args)
        {
            if (args.Any(a => string.Equals(a, "--quit", StringComparison.OrdinalIgnoreCase)))
            {
                QuitRunningInstance();
                return;
            }

            bool created;
            using (var mutex = new Mutex(true, InstanceName, out created))
            {
                if (!created) return;
                try { Native.SetProcessDpiAwarenessContext(new IntPtr(-4)); } catch (EntryPointNotFoundException) { }
                Application.SetUnhandledExceptionMode(UnhandledExceptionMode.CatchException);
                Application.EnableVisualStyles();
                Application.SetCompatibleTextRenderingDefault(false);

                var app = new SwitcherApp();
                Application.ThreadException += (s, e) => app.Log("error: " + e.Exception);
                AppDomain.CurrentDomain.UnhandledException += (s, e) =>
                {
                    app.Log("fatal: " + e.ExceptionObject);
                    app.RestoreHiddenWindows();
                };

                // `HeliumProfileSwitcher.exe --quit` (used by install/uninstall) asks us to exit
                // cleanly, so hidden windows are put back instead of being stranded by a kill.
                var quitEvent = new EventWaitHandle(false, EventResetMode.AutoReset, QuitEventName);
                var quitWatcher = new Thread(() => { quitEvent.WaitOne(); app.RequestExit(); });
                quitWatcher.IsBackground = true;
                quitWatcher.Start();

                Application.Run(app);
            }
        }

        static void QuitRunningInstance()
        {
            EventWaitHandle quit;
            if (!EventWaitHandle.TryOpenExisting(QuitEventName, out quit)) return; // not running
            quit.Set();
            Mutex instance;
            if (!Mutex.TryOpenExisting(InstanceName, out instance)) return;
            try { instance.WaitOne(10000); }      // released when the running instance exits
            catch (AbandonedMutexException) { }   // it exited without releasing: also gone
        }
    }

    sealed class Profile
    {
        public string Dir;
        public string Name;
    }

    struct Mods
    {
        public bool Ctrl, Alt, AltGr, Shift, Win;
    }

    sealed class Hotkey
    {
        public int Vk;
        public bool Ctrl, Alt, Shift, Win;
        public string Text;

        public static Hotkey Parse(string s, bool modifiersOnly)
        {
            if (string.IsNullOrWhiteSpace(s)) return null;
            var hk = new Hotkey { Text = s.Trim() };
            foreach (string raw in s.Split('+'))
            {
                string t = raw.Trim();
                if (t.Length == 0) continue;
                switch (t.ToLowerInvariant())
                {
                    case "ctrl": case "control": hk.Ctrl = true; continue;
                    case "alt": hk.Alt = true; continue;
                    case "shift": hk.Shift = true; continue;
                    case "win": case "windows": hk.Win = true; continue;
                }
                if (modifiersOnly) throw new FormatException("'" + t + "' is not a modifier (use Ctrl, Alt, Shift, Win)");
                if (t.Length == 1 && char.IsLetterOrDigit(t[0]))
                {
                    hk.Vk = char.ToUpperInvariant(t[0]);
                }
                else
                {
                    Keys k;
                    if (!Enum.TryParse(t, true, out k)) throw new FormatException("unknown key '" + t + "'");
                    hk.Vk = (int)k;
                }
            }
            if (!modifiersOnly && hk.Vk == 0) throw new FormatException("no key in '" + s + "'");
            if (!hk.Ctrl && !hk.Alt && !hk.Shift && !hk.Win) throw new FormatException("'" + s + "' needs at least one modifier");
            return hk;
        }

        public bool ModsMatch(Mods m)
        {
            return m.Ctrl == Ctrl && m.Alt == Alt && m.Shift == Shift && m.Win == Win;
        }
    }

    sealed class Config
    {
        public Hotkey Next, Prev, Jump;
        public bool ShowName = true;
        public bool CloseHiddenWithLast = false;
        public string HeliumExe = "";
        public List<string> Errors = new List<string>();

        public const string DefaultText =
@"; Helium Profile Switcher settings. After editing, use ""Reload settings"" in the tray menu.
;
; Hotkeys only act while a Helium window is focused; in every other app the keys pass through.
; Modifiers: Ctrl, Alt, Shift, Win. Keys: Left, Right, Up, Down, PageUp, PageDown, A-Z, 0-9, F1-F12...
; Alt means the LEFT Alt key, so AltGr characters keep working.
NextProfile=Ctrl+Alt+Right
PreviousProfile=Ctrl+Alt+Left

; Modifiers for jumping straight to profile 1-9 (in Helium's profile order). Leave empty to turn off.
JumpToProfile=Ctrl+Alt

; Briefly show the profile's name when switching.
ShowName=true

; What happens when you close the last Helium window on screen while other profiles are hidden:
;   false = the next hidden profile comes back in the same spot (nothing is closed that you can't see)
;   true  = the hidden profile windows are closed too, so Helium quits completely. Their open tabs
;           only come back if Helium is set to ""Continue where you left off"" in each profile.
CloseHiddenWithLast=false

; Path to Helium's chrome.exe. Leave empty for the default install location.
HeliumExe=
";

        public static Config Load(string path)
        {
            var c = new Config();
            if (!File.Exists(path)) File.WriteAllText(path, DefaultText);
            var values = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            foreach (string line in File.ReadAllLines(path))
            {
                string t = line.Trim();
                if (t.Length == 0 || t[0] == ';' || t[0] == '#') continue;
                int eq = t.IndexOf('=');
                if (eq > 0) values[t.Substring(0, eq).Trim()] = t.Substring(eq + 1).Trim();
            }
            c.Next = c.ReadHotkey(values, "NextProfile", "Ctrl+Alt+Right", false);
            c.Prev = c.ReadHotkey(values, "PreviousProfile", "Ctrl+Alt+Left", false);
            c.Jump = c.ReadHotkey(values, "JumpToProfile", "Ctrl+Alt", true);
            c.ShowName = ReadBool(values, "ShowName", true);
            c.CloseHiddenWithLast = ReadBool(values, "CloseHiddenWithLast", false);
            string exe;
            if (values.TryGetValue("HeliumExe", out exe)) c.HeliumExe = exe.Trim('"');
            return c;
        }

        Hotkey ReadHotkey(Dictionary<string, string> values, string key, string fallback, bool modifiersOnly)
        {
            string v;
            if (!values.TryGetValue(key, out v)) v = fallback;
            try { return Hotkey.Parse(v, modifiersOnly); }
            catch (FormatException e)
            {
                Errors.Add(key + ": " + e.Message);
                return Hotkey.Parse(fallback, modifiersOnly);
            }
        }

        static bool ReadBool(Dictionary<string, string> values, string key, bool fallback)
        {
            string v;
            if (!values.TryGetValue(key, out v)) return fallback;
            v = v.ToLowerInvariant();
            if (v == "true" || v == "yes" || v == "1" || v == "on") return true;
            if (v == "false" || v == "no" || v == "0" || v == "off") return false;
            return fallback;
        }
    }

    sealed class SwitcherApp : ApplicationContext
    {
        const string RunKey = @"Software\Microsoft\Windows\CurrentVersion\Run";
        const string RunName = "HeliumProfileSwitcher";
        static readonly Regex ProfileArg = new Regex("--profile-directory=(?:\"([^\"]*)\"|(\\S+))", RegexOptions.IgnoreCase);

        readonly string dataDir, settingsFile, stateFile, logFile;
        string heliumExe, localState;
        volatile Config cfg;

        readonly NotifyIcon tray;
        readonly Control ui;
        readonly ToastWindow toast;

        // All state below is touched only on the UI thread.
        readonly Dictionary<IntPtr, string> known = new Dictionary<IntPtr, string>();      // window -> profile dir
        readonly HashSet<IntPtr> hidden = new HashSet<IntPtr>();                          // windows we hid
        readonly Dictionary<string, IntPtr> lastActive = new Dictionary<string, IntPtr>(StringComparer.OrdinalIgnoreCase);
        string activeProfileValue;
        readonly List<string> profileMru = new List<string>();                             // most recently used first
        string activeProfile
        {
            get { return activeProfileValue; }
            set
            {
                activeProfileValue = value;
                if (value == null) return;
                profileMru.RemoveAll(x => Same(x, value));
                profileMru.Insert(0, value);
            }
        }
        List<Profile> profiles = new List<Profile>();
        volatile int profileCount;
        bool exiting;

        readonly Native.WinEventProc winEventProc;
        readonly Native.LowLevelKeyboardProc keyboardProc;
        IntPtr foregroundHook, objectHook;
        readonly HashSet<int> swallowed = new HashSet<int>();  // keyboard-hook thread only

        public SwitcherApp()
        {
            dataDir = Path.GetDirectoryName(Application.ExecutablePath);
            settingsFile = Path.Combine(dataDir, "settings.ini");
            stateFile = Path.Combine(dataDir, "hidden-windows.txt");
            logFile = Path.Combine(dataDir, "switcher.log");

            ui = new Control();
            ui.CreateControl();
            toast = new ToastWindow();

            tray = new NotifyIcon { Icon = MakeIcon(), Text = "Helium Profile Switcher", ContextMenuStrip = new ContextMenuStrip() };
            tray.ContextMenuStrip.Opening += (s, e) => { BuildMenu(); e.Cancel = false; };
            tray.MouseUp += (s, e) =>
            {
                if (e.Button != MouseButtons.Left) return;
                var show = typeof(NotifyIcon).GetMethod("ShowContextMenu", BindingFlags.Instance | BindingFlags.NonPublic);
                if (show != null) show.Invoke(tray, null);
            };

            ReloadConfig(false);
            BuildMenu();
            tray.Visible = true;

            winEventProc = OnWinEvent;
            keyboardProc = OnKey;
            foregroundHook = Native.SetWinEventHook(Native.EVENT_SYSTEM_FOREGROUND, Native.EVENT_SYSTEM_FOREGROUND, IntPtr.Zero,
                winEventProc, 0, 0, Native.WINEVENT_OUTOFCONTEXT | Native.WINEVENT_SKIPOWNPROCESS);
            objectHook = Native.SetWinEventHook(Native.EVENT_OBJECT_DESTROY, Native.EVENT_OBJECT_SHOW, IntPtr.Zero,
                winEventProc, 0, 0, Native.WINEVENT_OUTOFCONTEXT | Native.WINEVENT_SKIPOWNPROCESS);
            StartKeyboardHook();

            AdoptExistingWindows();
        }

        // ---------- configuration ----------

        void ReloadConfig(bool announce)
        {
            var c = Config.Load(settingsFile);
            string local = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            heliumExe = c.HeliumExe.Length > 0 ? c.HeliumExe : Path.Combine(local, @"imput\Helium\Application\chrome.exe");
            localState = Path.Combine(Path.GetDirectoryName(Path.GetDirectoryName(heliumExe)), "User Data", "Local State");
            cfg = c;
            RefreshProfiles();
            if (c.Errors.Count > 0)
                tray.ShowBalloonTip(8000, "Helium Profile Switcher: settings problem", string.Join("\n", c.Errors), ToolTipIcon.Warning);
            else if (announce)
                tray.ShowBalloonTip(2000, "Helium Profile Switcher", "Settings reloaded.", ToolTipIcon.Info);
            if (!File.Exists(heliumExe))
                tray.ShowBalloonTip(8000, "Helium Profile Switcher", "Helium not found at " + heliumExe + ". Set HeliumExe in settings.", ToolTipIcon.Warning);
        }

        void RefreshProfiles()
        {
            var list = new List<Profile>();
            try
            {
                string json;
                using (var fs = new FileStream(localState, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
                using (var sr = new StreamReader(fs)) json = sr.ReadToEnd();
                var root = new JavaScriptSerializer { MaxJsonLength = int.MaxValue }.DeserializeObject(json) as Dictionary<string, object>;
                object o;
                var prof = root != null && root.TryGetValue("profile", out o) ? o as Dictionary<string, object> : null;
                var cache = prof != null && prof.TryGetValue("info_cache", out o) ? o as Dictionary<string, object> : null;
                if (cache != null)
                {
                    var order = new List<string>();
                    if (prof.TryGetValue("profiles_order", out o) && o is object[]) order.AddRange(((object[])o).OfType<string>());
                    foreach (string dir in cache.Keys.OrderBy(k => k, StringComparer.OrdinalIgnoreCase))
                        if (!order.Contains(dir)) order.Add(dir);
                    foreach (string dir in order)
                    {
                        if (!cache.TryGetValue(dir, out o)) continue;
                        var info = o as Dictionary<string, object>;
                        if (info == null || Flag(info, "is_ephemeral") || Flag(info, "is_omitted_from_profile_list")) continue;
                        object n;
                        string name = info.TryGetValue("name", out n) && n is string && ((string)n).Length > 0 ? (string)n : dir;
                        list.Add(new Profile { Dir = dir, Name = name });
                    }
                }
            }
            catch (Exception e) { Log("could not read profiles from Local State: " + e.Message); }
            profiles = list;
            profileCount = list.Count;
        }

        static bool Flag(Dictionary<string, object> d, string key)
        {
            object o;
            return d.TryGetValue(key, out o) && o is bool && (bool)o;
        }

        string NameOf(string dir)
        {
            foreach (var p in profiles) if (Same(p.Dir, dir)) return p.Name;
            return dir;
        }

        static bool Same(string a, string b)
        {
            return a != null && b != null && string.Equals(a, b, StringComparison.OrdinalIgnoreCase);
        }

        // ---------- recognising Helium windows ----------

        bool IsHeliumTopLevel(IntPtr h)
        {
            if (h == IntPtr.Zero || Native.GetWindow(h, Native.GW_OWNER) != IntPtr.Zero) return false;
            var cls = new StringBuilder(64);
            Native.GetClassName(h, cls, cls.Capacity);
            if (cls.ToString() != "Chrome_WidgetWin_1") return false;
            return string.Equals(Native.ProcessPath(h), heliumExe, StringComparison.OrdinalIgnoreCase);
        }

        // A normal Helium browser window (not an installed web app, popup helper or notification).
        bool TryGetProfile(IntPtr h, out string profile)
        {
            profile = null;
            if (!IsHeliumTopLevel(h)) return false;
            string rc = Native.GetRelaunchCommand(h);
            if (rc == null) return false;
            if (rc.IndexOf("--app-id", StringComparison.OrdinalIgnoreCase) >= 0 || rc.IndexOf("--app=", StringComparison.OrdinalIgnoreCase) >= 0) return false;
            var m = ProfileArg.Match(rc);
            if (!m.Success) return false;
            profile = m.Groups[1].Success ? m.Groups[1].Value : m.Groups[2].Value;
            return profile.Length > 0;
        }

        List<KeyValuePair<IntPtr, string>> EnumHelium()
        {
            var list = new List<KeyValuePair<IntPtr, string>>();
            Native.EnumWindows((h, l) =>
            {
                string p;
                if (TryGetProfile(h, out p)) list.Add(new KeyValuePair<IntPtr, string>(h, p));
                return true;
            }, IntPtr.Zero);
            return list; // top of the z-order first
        }

        bool IsKnownAs(IntPtr h, string dir)
        {
            string p;
            return Native.IsWindow(h) && known.TryGetValue(h, out p) && Same(p, dir);
        }

        IntPtr VisibleWindowOf(string dir)
        {
            IntPtr la;
            if (lastActive.TryGetValue(dir, out la) && IsKnownAs(la, dir) && Native.IsWindowVisible(la)) return la;
            foreach (var w in EnumHelium())
                if (Same(w.Value, dir) && Native.IsWindowVisible(w.Key)) { known[w.Key] = w.Value; return w.Key; }
            return IntPtr.Zero;
        }

        IntPtr AnyWindowOf(string dir)
        {
            IntPtr la;
            if (lastActive.TryGetValue(dir, out la) && IsKnownAs(la, dir)) return la;
            foreach (var w in EnumHelium())
                if (Same(w.Value, dir)) { known[w.Key] = w.Value; return w.Key; }
            return IntPtr.Zero;
        }

        // The Helium window the user is looking at right now.
        IntPtr CurrentWindow()
        {
            IntPtr fg = Native.GetAncestor(Native.GetForegroundWindow(), Native.GA_ROOT);
            string p;
            if (fg != IntPtr.Zero && Native.IsWindowVisible(fg) && !hidden.Contains(fg))
            {
                if (known.TryGetValue(fg, out p) && Native.IsWindow(fg)) return fg;
                if (TryGetProfile(fg, out p)) { known[fg] = p; return fg; }
            }
            if (activeProfile != null)
            {
                IntPtr w = VisibleWindowOf(activeProfile);
                if (w != IntPtr.Zero) return w;
            }
            foreach (var w in EnumHelium())
                if (Native.IsWindowVisible(w.Key) && !hidden.Contains(w.Key)) { known[w.Key] = w.Value; return w.Key; }
            return IntPtr.Zero;
        }

        // ---------- switching ----------

        void Cycle(int step)
        {
            RefreshProfiles();
            if (profiles.Count == 0) return;
            IntPtr cur = CurrentWindow();
            string curDir = activeProfile;
            if (cur != IntPtr.Zero) known.TryGetValue(cur, out curDir);
            int i = profiles.FindIndex(p => Same(p.Dir, curDir));
            int n = profiles.Count;
            int next = i < 0 ? (step > 0 ? 0 : n - 1) : ((i + step) % n + n) % n;
            SwitchTo(profiles[next].Dir);
        }

        void JumpTo(int index)
        {
            RefreshProfiles();
            if (index >= 0 && index < profiles.Count) SwitchTo(profiles[index].Dir);
        }

        void SwitchTo(string dir)
        {
            IntPtr cur = CurrentWindow();
            string curDir = null;
            if (cur != IntPtr.Zero) known.TryGetValue(cur, out curDir);

            if (Same(curDir, dir))
            {
                ForceForeground(cur);
                MarkActive(cur, dir);
                Flash(NameOf(dir), cur);
                return;
            }

            IntPtr target = AnyWindowOf(dir);
            if (target != IntPtr.Zero)
            {
                if (cur != IntPtr.Zero) Present(target, cur, dir);
                else
                {
                    Native.ShowWindow(target, Native.IsIconic(target) ? Native.SW_RESTORE : Native.SW_SHOW);
                    ForceForeground(target);
                    MarkActive(target, dir);
                    Flash(NameOf(dir), target);
                }
                return;
            }

            // No window for that profile yet: ask Helium for one. OnShown() moves it into place.
            if (!File.Exists(heliumExe))
            {
                tray.ShowBalloonTip(5000, "Helium Profile Switcher", "Helium not found at " + heliumExe, ToolTipIcon.Warning);
                return;
            }
            if (cur != IntPtr.Zero) MarkActive(cur, curDir);
            Process.Start(new ProcessStartInfo(heliumExe, "--profile-directory=\"" + dir + "\"") { UseShellExecute = false });
            if (cur != IntPtr.Zero) Flash(NameOf(dir), cur);
        }

        // Put `target` exactly where `current` is, bring it to the front, hide `current`.
        void Present(IntPtr target, IntPtr current, string dir)
        {
            var wp = Native.WINDOWPLACEMENT.Create();
            Native.GetWindowPlacement(current, ref wp);
            bool minimized = Native.IsIconic(current);
            bool maximized = minimized ? (wp.flags & Native.WPF_RESTORETOMAXIMIZED) != 0 : Native.IsZoomed(current);
            Native.RECT r;
            Native.GetWindowRect(current, out r);

            var twp = wp;
            twp.flags = 0;
            twp.showCmd = maximized ? Native.SW_SHOWMAXIMIZED : Native.SW_SHOWNORMAL;
            Native.SetWindowPlacement(target, ref twp);
            if (!maximized && !minimized) // also covers snapped windows, whose real rect differs from the "normal" one
                Native.SetWindowPos(target, IntPtr.Zero, r.Left, r.Top, r.Right - r.Left, r.Bottom - r.Top, Native.SWP_NOZORDER | Native.SWP_NOACTIVATE);
            ForceForeground(target);

            Native.ShowWindow(current, Native.SW_HIDE);
            hidden.Add(current);
            MarkActive(target, dir);
            SaveState();
            Flash(NameOf(dir), target);
        }

        void MarkActive(IntPtr h, string dir)
        {
            activeProfile = dir;
            lastActive[dir] = h;
            known[h] = dir;
            if (hidden.Remove(h)) SaveState();
        }

        static void ForceForeground(IntPtr h)
        {
            IntPtr fg = Native.GetForegroundWindow();
            uint pid;
            uint fgThread = Native.GetWindowThreadProcessId(fg, out pid);
            uint me = Native.GetCurrentThreadId();
            bool attached = fgThread != 0 && fgThread != me && Native.AttachThreadInput(me, fgThread, true);
            Native.BringWindowToTop(h);
            Native.SetForegroundWindow(h);
            if (attached) Native.AttachThreadInput(me, fgThread, false);
        }

        void Flash(string text, IntPtr over)
        {
            if (cfg.ShowName && over != IntPtr.Zero) toast.Flash(text, over);
        }

        // ---------- window events ----------

        void OnWinEvent(IntPtr hook, uint ev, IntPtr hwnd, int idObject, int idChild, uint thread, uint time)
        {
            if (exiting || hwnd == IntPtr.Zero || idObject != 0 || idChild != 0) return;
            try
            {
                if (ev == Native.EVENT_OBJECT_DESTROY)
                {
                    if (known.ContainsKey(hwnd)) OnDestroyed(hwnd);
                }
                else if (ev == Native.EVENT_OBJECT_SHOW)
                {
                    if (Native.GetAncestor(hwnd, Native.GA_ROOT) == hwnd && IsHeliumTopLevel(hwnd))
                        Defer(40, () => OnShown(hwnd, 0));
                }
                else if (ev == Native.EVENT_SYSTEM_FOREGROUND)
                {
                    OnForeground(Native.GetAncestor(hwnd, Native.GA_ROOT));
                }
            }
            catch (Exception e) { Log("event error: " + e); }
        }

        void OnForeground(IntPtr h)
        {
            // Windows that are new or that we hid are handled by OnShown, which may move them first.
            string p;
            if (h == IntPtr.Zero || hidden.Contains(h) || !known.TryGetValue(h, out p)) return;
            activeProfile = p;
            lastActive[p] = h;
        }

        void OnShown(IntPtr h, int attempt)
        {
            if (exiting || !Native.IsWindow(h) || !Native.IsWindowVisible(h)) return;
            string p;
            if (!TryGetProfile(h, out p))
            {
                // A new browser window may get its relaunch command just after it appears.
                if (attempt < 6) Defer(80, () => OnShown(h, attempt + 1));
                return;
            }
            known[h] = p;
            if (hidden.Remove(h)) SaveState();

            IntPtr current = activeProfile != null && !Same(p, activeProfile) ? VisibleWindowOf(activeProfile) : IntPtr.Zero;
            if (current == IntPtr.Zero || current == h)
            {
                // Same profile as the one on screen (new window, tab dragged out...), or nothing else on screen.
                if (activeProfile == null || Native.GetAncestor(Native.GetForegroundWindow(), Native.GA_ROOT) == h)
                {
                    activeProfile = p;
                    lastActive[p] = h;
                }
                return;
            }
            // Another profile's window appeared (Helium's profile menu, a link, the switcher launching it): fold it in.
            Present(h, current, p);
        }

        void OnDestroyed(IntPtr h)
        {
            string p = known[h];
            known.Remove(h);
            bool wasHidden = hidden.Remove(h);
            if (wasHidden) SaveState();
            IntPtr la;
            if (lastActive.TryGetValue(p, out la) && la == h) lastActive.Remove(p);
            if (wasHidden || hidden.Count == 0) return;

            Defer(400, () =>
            {
                hidden.RemoveWhere(w => !Native.IsWindow(w)); // Helium quitting closes them all at once
                if (hidden.Count == 0) return;
                foreach (var w in EnumHelium())
                    if (Native.IsWindowVisible(w.Key)) return; // something of Helium is still on screen

                if (cfg.CloseHiddenWithLast)
                {
                    Log("last visible Helium window closed; closing " + hidden.Count + " hidden profile window(s)");
                    foreach (IntPtr w in hidden.ToList())
                        Native.PostMessage(w, Native.WM_CLOSE, IntPtr.Zero, IntPtr.Zero);
                    activeProfile = null;
                    return;
                }

                // Never close tabs the user can't see: bring a hidden profile back in the same spot
                // (hidden windows were parked where the active one was), so nothing runs invisibly either.
                IntPtr next = MostRecentHidden();
                string dir;
                if (!known.TryGetValue(next, out dir) && !TryGetProfile(next, out dir)) return;
                Native.ShowWindow(next, Native.IsIconic(next) ? Native.SW_RESTORE : Native.SW_SHOW);
                ForceForeground(next);
                MarkActive(next, dir);
                SaveState();
                Flash(NameOf(dir), next);
            });
        }

        // The hidden window of the most recently used profile.
        IntPtr MostRecentHidden()
        {
            foreach (string dir in profileMru)
            {
                IntPtr la;
                if (lastActive.TryGetValue(dir, out la) && hidden.Contains(la)) return la;
                foreach (IntPtr w in hidden)
                {
                    string p;
                    if (known.TryGetValue(w, out p) && Same(p, dir)) return w;
                }
            }
            return hidden.First();
        }

        void Defer(int ms, Action action)
        {
            var t = new System.Windows.Forms.Timer { Interval = ms };
            t.Tick += (s, e) =>
            {
                t.Stop();
                t.Dispose();
                try { action(); }
                catch (Exception ex) { Log("deferred error: " + ex); }
            };
            t.Start();
        }

        // On start: re-adopt windows hidden by an earlier run, and leave one profile on screen.
        void AdoptExistingWindows()
        {
            var windows = EnumHelium();
            foreach (var w in windows) known[w.Key] = w.Value;

            try
            {
                if (File.Exists(stateFile))
                    foreach (string line in File.ReadAllLines(stateFile))
                    {
                        long v;
                        if (!long.TryParse(line.Trim(), out v)) continue;
                        var h = new IntPtr(v);
                        if (known.ContainsKey(h) && !Native.IsWindowVisible(h)) hidden.Add(h);
                    }
            }
            catch (Exception e) { Log("could not read state: " + e.Message); }

            var visible = windows.Where(w => Native.IsWindowVisible(w.Key)).ToList();
            if (visible.Count > 0)
            {
                var front = visible.FirstOrDefault(w => !Native.IsIconic(w.Key));
                if (front.Key == IntPtr.Zero) front = visible[0];
                activeProfile = front.Value;
                lastActive[front.Value] = front.Key;
                foreach (var w in visible)
                {
                    if (Same(w.Value, activeProfile)) continue;
                    Native.ShowWindow(w.Key, Native.SW_HIDE);
                    hidden.Add(w.Key);
                    if (!lastActive.ContainsKey(w.Value)) lastActive[w.Value] = w.Key;
                }
            }
            SaveState();
        }

        void SaveState()
        {
            try { File.WriteAllLines(stateFile, hidden.Select(h => h.ToInt64().ToString()).ToArray()); }
            catch (Exception e) { Log("could not save state: " + e.Message); }
        }

        public void RequestExit()
        {
            ui.BeginInvoke((Action)ExitThread);
        }

        public void RestoreHiddenWindows()
        {
            foreach (IntPtr h in hidden.ToList())
                if (Native.IsWindow(h)) Native.ShowWindow(h, Native.SW_SHOWMINNOACTIVE);
            hidden.Clear();
            SaveState();
        }

        // ---------- keyboard ----------

        void StartKeyboardHook()
        {
            var t = new Thread(() =>
            {
                IntPtr hook = Native.SetWindowsHookEx(Native.WH_KEYBOARD_LL, keyboardProc, Native.GetModuleHandle(null), 0);
                if (hook == IntPtr.Zero) Log("keyboard hook failed: " + Marshal.GetLastWin32Error());
                Application.Run(); // message loop that drives the hook; ends with the process
            });
            t.IsBackground = true;
            t.Name = "keyboard hook";
            t.SetApartmentState(ApartmentState.STA);
            t.Start();
        }

        // Runs on the keyboard-hook thread: keep it quick, do the work on the UI thread.
        IntPtr OnKey(int nCode, IntPtr wParam, IntPtr lParam)
        {
            if (nCode >= 0)
            {
                int msg = wParam.ToInt32();
                int vk = Marshal.ReadInt32(lParam);
                bool down = msg == Native.WM_KEYDOWN || msg == Native.WM_SYSKEYDOWN;
                bool up = msg == Native.WM_KEYUP || msg == Native.WM_SYSKEYUP;
                if (down && swallowed.Contains(vk)) return new IntPtr(1); // auto-repeat of a hotkey
                if (up && swallowed.Remove(vk)) return new IntPtr(1);
                if (down)
                {
                    Action action = MatchHotkey(vk);
                    if (action != null && IsHeliumTopLevel(Native.GetAncestor(Native.GetForegroundWindow(), Native.GA_ROOT)))
                    {
                        swallowed.Add(vk);
                        ui.BeginInvoke(action);
                        return new IntPtr(1);
                    }
                }
            }
            return Native.CallNextHookEx(IntPtr.Zero, nCode, wParam, lParam);
        }

        Action MatchHotkey(int vk)
        {
            Config c = cfg;
            Mods m = Native.CurrentMods();
            if (m.AltGr) return null;
            if (c.Next != null && vk == c.Next.Vk && c.Next.ModsMatch(m)) return () => Cycle(1);
            if (c.Prev != null && vk == c.Prev.Vk && c.Prev.ModsMatch(m)) return () => Cycle(-1);
            if (c.Jump != null && vk >= '1' && vk <= '9' && vk - '0' <= profileCount && c.Jump.ModsMatch(m))
            {
                int index = vk - '1';
                return () => JumpTo(index);
            }
            return null;
        }

        // ---------- tray ----------

        void BuildMenu()
        {
            RefreshProfiles();
            Config c = cfg;
            var items = tray.ContextMenuStrip.Items;
            items.Clear();
            for (int i = 0; i < profiles.Count; i++)
            {
                string dir = profiles[i].Dir;
                var item = new ToolStripMenuItem(profiles[i].Name) { Checked = Same(dir, activeProfile) };
                if (c.Jump != null && i < 9) item.ShortcutKeyDisplayString = c.Jump.Text + "+" + (i + 1);
                item.Click += (s, e) => SwitchTo(dir);
                items.Add(item);
            }
            if (profiles.Count == 0) items.Add(new ToolStripMenuItem("No Helium profiles found") { Enabled = false });

            items.Add(new ToolStripSeparator());
            if (c.Next != null || c.Prev != null)
                items.Add(new ToolStripMenuItem("Next / previous: " + (c.Next != null ? c.Next.Text : "-") + "  /  " + (c.Prev != null ? c.Prev.Text : "-")) { Enabled = false });

            var startup = new ToolStripMenuItem("Start with Windows") { Checked = StartupEnabled() };
            startup.Click += (s, e) => SetStartup(!StartupEnabled());
            items.Add(startup);
            var edit = new ToolStripMenuItem("Edit settings...");
            edit.Click += (s, e) => Process.Start("notepad.exe", "\"" + settingsFile + "\"");
            items.Add(edit);
            var reload = new ToolStripMenuItem("Reload settings");
            reload.Click += (s, e) => ReloadConfig(true);
            items.Add(reload);
            items.Add(new ToolStripSeparator());
            var quit = new ToolStripMenuItem("Quit (shows hidden windows)");
            quit.Click += (s, e) => ExitThread();
            items.Add(quit);
        }

        static bool StartupEnabled()
        {
            using (var k = Registry.CurrentUser.OpenSubKey(RunKey))
                return k != null && k.GetValue(RunName) != null;
        }

        static void SetStartup(bool on)
        {
            using (var k = Registry.CurrentUser.CreateSubKey(RunKey))
            {
                if (on) k.SetValue(RunName, "\"" + Application.ExecutablePath + "\"");
                else k.DeleteValue(RunName, false);
            }
        }

        protected override void ExitThreadCore()
        {
            exiting = true;
            if (foregroundHook != IntPtr.Zero) Native.UnhookWinEvent(foregroundHook);
            if (objectHook != IntPtr.Zero) Native.UnhookWinEvent(objectHook);
            RestoreHiddenWindows();
            tray.Visible = false;
            tray.Dispose();
            toast.Dispose();
            base.ExitThreadCore();
        }

        public void Log(string message)
        {
            try { File.AppendAllText(logFile, DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + "  " + message + Environment.NewLine); }
            catch { /* logging must never take the app down */ }
        }

        static Icon MakeIcon()
        {
            using (var bmp = new Bitmap(32, 32))
            {
                using (var g = Graphics.FromImage(bmp))
                {
                    g.SmoothingMode = SmoothingMode.AntiAlias;
                    g.Clear(Color.Transparent);
                    using (var back = Rounded(new RectangleF(2, 2, 19, 19), 5))
                    using (var brush = new SolidBrush(Color.FromArgb(255, 125, 135, 155)))
                        g.FillPath(brush, back);
                    using (var front = Rounded(new RectangleF(11, 11, 19, 19), 5))
                    using (var brush = new SolidBrush(Color.FromArgb(255, 88, 140, 255)))
                    using (var pen = new Pen(Color.White, 2f))
                    {
                        g.FillPath(brush, front);
                        g.DrawPath(pen, front);
                    }
                }
                return Icon.FromHandle(bmp.GetHicon());
            }
        }

        static GraphicsPath Rounded(RectangleF r, float radius)
        {
            var p = new GraphicsPath();
            float d = radius * 2;
            p.AddArc(r.X, r.Y, d, d, 180, 90);
            p.AddArc(r.Right - d, r.Y, d, d, 270, 90);
            p.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90);
            p.AddArc(r.X, r.Bottom - d, d, d, 90, 90);
            p.CloseFigure();
            return p;
        }
    }

    // The little "Work" pill shown when switching. Never takes focus, clicks go through it.
    sealed class ToastWindow : Form
    {
        readonly System.Windows.Forms.Timer timer = new System.Windows.Forms.Timer { Interval = 15 };
        string text = "";
        DateTime shownAt;

        public ToastWindow()
        {
            FormBorderStyle = FormBorderStyle.None;
            ShowInTaskbar = false;
            StartPosition = FormStartPosition.Manual;
            TopMost = true;
            BackColor = Color.FromArgb(30, 30, 34);
            ForeColor = Color.FromArgb(240, 240, 245);
            DoubleBuffered = true;
            Opacity = 0;
            timer.Tick += (s, e) => Step();
        }

        protected override bool ShowWithoutActivation { get { return true; } }

        protected override CreateParams CreateParams
        {
            get
            {
                var cp = base.CreateParams;
                cp.ExStyle |= 0x08000000 /*NOACTIVATE*/ | 0x80 /*TOOLWINDOW*/ | 0x20 /*TRANSPARENT*/ | 0x8 /*TOPMOST*/;
                return cp;
            }
        }

        public void Flash(string message, IntPtr over)
        {
            Native.RECT r;
            if (!Native.GetWindowRect(over, out r)) return;
            uint dpi = 96;
            try { dpi = Native.GetDpiForWindow(over); } catch (EntryPointNotFoundException) { }
            float s = (dpi == 0 ? 96 : dpi) / 96f;

            Font old = Font;
            Font = new Font("Segoe UI Semibold", 15f * s, FontStyle.Regular, GraphicsUnit.Pixel);
            if (old != null && old != Control.DefaultFont) old.Dispose();
            text = message;
            Size size = TextRenderer.MeasureText(text, Font);
            int w = size.Width + (int)(36 * s), h = size.Height + (int)(14 * s);
            int x = r.Left + ((r.Right - r.Left) - w) / 2, y = r.Top + (int)(64 * s);

            if (!Visible) Show();
            int round = 2; // DWMWCP_ROUND
            Native.DwmSetWindowAttribute(Handle, 33, ref round, sizeof(int));
            Native.SetWindowPos(Handle, new IntPtr(-1), x, y, w, h, Native.SWP_NOACTIVATE | Native.SWP_SHOWWINDOW);
            Opacity = 0.96;
            shownAt = DateTime.UtcNow;
            Invalidate();
            timer.Start();
        }

        void Step()
        {
            double t = (DateTime.UtcNow - shownAt).TotalMilliseconds;
            if (t < 650) return;
            double o = 0.96 * (1 - (t - 650) / 250);
            if (o <= 0)
            {
                timer.Stop();
                Opacity = 0;
                Hide();
                return;
            }
            Opacity = o;
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            TextRenderer.DrawText(e.Graphics, text, Font, ClientRectangle, ForeColor,
                TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPadding);
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing) timer.Dispose();
            base.Dispose(disposing);
        }
    }

    static class Native
    {
        public const int SW_HIDE = 0, SW_SHOWNORMAL = 1, SW_SHOWMAXIMIZED = 3, SW_SHOW = 5, SW_SHOWMINNOACTIVE = 7, SW_RESTORE = 9;
        public const uint GW_OWNER = 4, GA_ROOT = 2;
        public const int WPF_RESTORETOMAXIMIZED = 2;
        public const uint SWP_NOZORDER = 0x4, SWP_NOACTIVATE = 0x10, SWP_SHOWWINDOW = 0x40;
        public const uint EVENT_SYSTEM_FOREGROUND = 0x3, EVENT_OBJECT_DESTROY = 0x8001, EVENT_OBJECT_SHOW = 0x8002;
        public const uint WINEVENT_OUTOFCONTEXT = 0, WINEVENT_SKIPOWNPROCESS = 2;
        public const int WH_KEYBOARD_LL = 13, WM_KEYDOWN = 0x100, WM_KEYUP = 0x101, WM_SYSKEYDOWN = 0x104, WM_SYSKEYUP = 0x105;
        public const uint WM_CLOSE = 0x10;

        public delegate bool EnumWindowsProc(IntPtr h, IntPtr l);
        public delegate void WinEventProc(IntPtr hook, uint ev, IntPtr hwnd, int idObject, int idChild, uint thread, uint time);
        public delegate IntPtr LowLevelKeyboardProc(int nCode, IntPtr wParam, IntPtr lParam);

        [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X, Y; }
        [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }

        [StructLayout(LayoutKind.Sequential)]
        public struct WINDOWPLACEMENT
        {
            public int length, flags, showCmd;
            public POINT ptMinPosition, ptMaxPosition;
            public RECT rcNormalPosition;
            public static WINDOWPLACEMENT Create()
            {
                var w = new WINDOWPLACEMENT();
                w.length = Marshal.SizeOf(typeof(WINDOWPLACEMENT));
                return w;
            }
        }

        [DllImport("user32.dll")] public static extern bool EnumWindows(EnumWindowsProc cb, IntPtr l);
        [DllImport("user32.dll")] public static extern bool IsWindow(IntPtr h);
        [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
        [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
        [DllImport("user32.dll")] public static extern bool IsZoomed(IntPtr h);
        [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetClassName(IntPtr h, StringBuilder sb, int n);
        [DllImport("user32.dll")] public static extern IntPtr GetWindow(IntPtr h, uint cmd);
        [DllImport("user32.dll")] public static extern IntPtr GetAncestor(IntPtr h, uint flags);
        [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
        [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
        [DllImport("user32.dll")] public static extern bool BringWindowToTop(IntPtr h);
        [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int cmd);
        [DllImport("user32.dll")] public static extern bool GetWindowPlacement(IntPtr h, ref WINDOWPLACEMENT wp);
        [DllImport("user32.dll")] public static extern bool SetWindowPlacement(IntPtr h, ref WINDOWPLACEMENT wp);
        [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
        [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
        [DllImport("user32.dll")] public static extern bool AttachThreadInput(uint attach, uint to, bool on);
        [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr h, uint msg, IntPtr w, IntPtr l);
        [DllImport("user32.dll")] public static extern IntPtr SetWinEventHook(uint min, uint max, IntPtr mod, WinEventProc proc, uint pid, uint tid, uint flags);
        [DllImport("user32.dll")] public static extern bool UnhookWinEvent(IntPtr hook);
        [DllImport("user32.dll", SetLastError = true)] public static extern IntPtr SetWindowsHookEx(int id, LowLevelKeyboardProc proc, IntPtr mod, uint tid);
        [DllImport("user32.dll")] public static extern IntPtr CallNextHookEx(IntPtr hook, int code, IntPtr w, IntPtr l);
        [DllImport("user32.dll")] public static extern short GetAsyncKeyState(int vk);
        [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr ctx);
        [DllImport("user32.dll")] public static extern uint GetDpiForWindow(IntPtr h);
        [DllImport("kernel32.dll")] public static extern uint GetCurrentThreadId();
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr GetModuleHandle(string name);
        [DllImport("kernel32.dll")] static extern IntPtr OpenProcess(uint access, bool inherit, uint pid);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, EntryPoint = "QueryFullProcessImageNameW")]
        static extern bool QueryFullProcessImageName(IntPtr process, uint flags, StringBuilder name, ref uint size);
        [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
        [DllImport("dwmapi.dll")] public static extern int DwmSetWindowAttribute(IntPtr h, int attr, ref int value, int size);

        static bool Down(int vk) { return (GetAsyncKeyState(vk) & 0x8000) != 0; }

        public static Mods CurrentMods()
        {
            Mods m;
            m.Ctrl = Down(0xA2) || Down(0xA3);
            m.Shift = Down(0xA0) || Down(0xA1);
            m.Alt = Down(0xA4);   // left Alt only
            m.AltGr = Down(0xA5); // right Alt / AltGr: never a hotkey, so typed characters stay intact
            m.Win = Down(0x5B) || Down(0x5C);
            return m;
        }

        public static string ProcessPath(IntPtr h)
        {
            uint pid;
            GetWindowThreadProcessId(h, out pid);
            if (pid == 0) return null;
            IntPtr process = OpenProcess(0x1000 /*QUERY_LIMITED_INFORMATION*/, false, pid);
            if (process == IntPtr.Zero) return null;
            try
            {
                var sb = new StringBuilder(1024);
                uint size = (uint)sb.Capacity;
                return QueryFullProcessImageName(process, 0, sb, ref size) ? sb.ToString() : null;
            }
            finally { CloseHandle(process); }
        }

        // ----- window property store (AppUserModel relaunch command) -----

        [StructLayout(LayoutKind.Sequential, Pack = 4)]
        struct PROPERTYKEY { public Guid fmtid; public uint pid; }

        [StructLayout(LayoutKind.Sequential)]
        struct PROPVARIANT { public ushort vt; public ushort r1, r2, r3; public IntPtr p; public IntPtr p2; }

        [ComImport, Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        interface IPropertyStore
        {
            [PreserveSig] int GetCount(out uint count);
            [PreserveSig] int GetAt(uint index, out PROPERTYKEY key);
            [PreserveSig] int GetValue(ref PROPERTYKEY key, out PROPVARIANT value);
            [PreserveSig] int SetValue(ref PROPERTYKEY key, ref PROPVARIANT value);
            [PreserveSig] int Commit();
        }

        [DllImport("shell32.dll")]
        static extern int SHGetPropertyStoreForWindow(IntPtr h, ref Guid riid, [MarshalAs(UnmanagedType.Interface)] out IPropertyStore store);
        [DllImport("ole32.dll")] static extern int PropVariantClear(ref PROPVARIANT pv);

        public static string GetRelaunchCommand(IntPtr h)
        {
            Guid iid = typeof(IPropertyStore).GUID;
            IPropertyStore store;
            if (SHGetPropertyStoreForWindow(h, ref iid, out store) != 0 || store == null) return null;
            try
            {
                // PKEY_AppUserModel_RelaunchCommand
                var key = new PROPERTYKEY { fmtid = new Guid("9F4C2855-9F79-4B39-A8D0-E1D42DE1D5F3"), pid = 2 };
                PROPVARIANT v;
                if (store.GetValue(ref key, out v) != 0) return null;
                try { return v.vt == 31 /*VT_LPWSTR*/ ? Marshal.PtrToStringUni(v.p) : null; }
                finally { PropVariantClear(ref v); }
            }
            finally { Marshal.ReleaseComObject(store); }
        }
    }
}
