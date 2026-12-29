// Looks at every open game about once a second and writes down what each won raid gave. The bot (RaidBot.ps1) starts it; it runs on
// its own thread, so a slow answer to Telegram never makes it miss a popup, and it ends with the bot.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;
using System.Globalization;
using System.IO;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;

public class RaidItem { public string Name = "", Rarity = ""; public string Grade = ""; public int Count, Kept, Quality = -1; public long Salvage; public DateTime Last; }
public class RaidSummary {
    public int Raids, Items, Kept; public long Gems; public DateTime First, Last;
    public List<RaidItem> List = new List<RaidItem>();
    public SortedDictionary<string, long> Loot = new SortedDictionary<string, long>(StringComparer.Ordinal);
}

// Every drop of the last days: in memory, and one line each in raid-rewards.txt.
public static class RaidLog {
    static readonly List<RaidReward> All = new List<RaidReward>();
    static string path;
    const string Clock = "yyyy-MM-ddTHH:mm:ssZ";

    static string Clean(string text) { return Regex.Replace(text ?? "", @"[\t\r\n]+", " "); }
    public static string Write(RaidReward r) {
        return string.Join("\t", new string[] { r.At.ToString(Clock, CultureInfo.InvariantCulture), Clean(r.Account), Clean(r.Boss), Clean(r.Level), r.Seconds.ToString(), Clean(r.Item), Clean(r.Rarity),
            r.Salvaged ? "salvaged" : r.Item == "" ? "" : "kept", r.Salvage.ToString(), r.Gems.ToString(), Clean(r.Loot), Clean(r.Stats), Clean(r.Note), Clean(r.Problem), Clean(r.Grade), r.Quality.ToString() });
    }
    public static RaidReward Parse(string line) {
        string[] p = line.Split('\t'); DateTime at; int seconds; long salvage, gems; int quality;
        if (p.Length < 16 || !DateTime.TryParseExact(p[0], Clock, CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal | DateTimeStyles.AdjustToUniversal, out at)) return null;
        if (!int.TryParse(p[4], out seconds) || !long.TryParse(p[8], out salvage) || !long.TryParse(p[9], out gems) || !int.TryParse(p[15], out quality)) return null;
        return new RaidReward { At = at, Account = p[1], Boss = p[2], Level = p[3], Seconds = seconds, Item = p[5], Rarity = p[6], Salvaged = p[7] == "salvaged", Salvage = salvage, Gems = gems, Loot = p[10], Stats = p[11], Note = p[12], Problem = p[13], Grade = p[14], Quality = quality };
    }

    // Reads the file and drops what is older than that from it. A broken line, like after a power cut, is skipped.
    public static void Load(string file, DateTime since) {
        lock (All) {
            path = file; All.Clear(); bool old = false;
            if (!File.Exists(file)) return;
            foreach (string line in File.ReadAllLines(file, Encoding.UTF8)) {
                RaidReward r = Parse(line);
                if (r == null || r.At < since) { old = true; continue; }
                All.Add(r); if (r.Problem == "") RaidReader.Learn(r.Item);
            }
            if (old) Rewrite();
        }
    }
    static void Rewrite() {
        var text = new StringBuilder(); foreach (RaidReward r in All) text.Append(Write(r)).Append("\r\n");
        File.WriteAllText(path + ".tmp", text.ToString(), new UTF8Encoding(false));
        if (File.Exists(path)) File.Replace(path + ".tmp", path, null); else File.Move(path + ".tmp", path);
    }
    // Forgets what is older than eight days while the bot runs. It waits until six more hours have come together, because
    // that writes the whole file again. True when it did.
    public const int Days = 8;
    public static bool Trim(DateTime now) {
        lock (All) {
            if (path == null || All.Count == 0 || All[0].At >= now.AddDays(-Days).AddHours(-6)) return false;
            DateTime since = now.AddDays(-Days); All.RemoveAll(r => r.At < since); All.TrimExcess(); Rewrite(); return true;
        }
    }
    public static void Add(RaidReward r) {
        lock (All) { All.Add(r); if (path != null) File.AppendAllText(path, Write(r) + "\r\n", new UTF8Encoding(false)); }
        if (r.Problem == "") RaidReader.Learn(r.Item);
    }

    static bool Fits(RaidReward r, DateTime since, string account) { return r.At >= since && (account == "" || r.Account == account); }

    // Gems counts both the raid's own gems and what salvaged items turned into.
    public static RaidSummary Sum(DateTime since, string account) {
        var sum = new RaidSummary(); var items = new Dictionary<string, RaidItem>();
        lock (All) foreach (RaidReward r in All) {
            if (!Fits(r, since, account)) continue;
            if (sum.Raids++ == 0) sum.First = r.At;
            sum.Last = r.At; sum.Gems += r.Gems + r.Salvage;
            foreach (string one in r.Loot.Split(new string[] { ", " }, StringSplitOptions.RemoveEmptyEntries)) {
                int cut = one.IndexOf(' '); long count, before;
                if (cut < 1 || !long.TryParse(one.Substring(0, cut), out count)) continue;
                string name = one.Substring(cut + 1); sum.Loot.TryGetValue(name, out before); sum.Loot[name] = before + count;
            }
            if (r.Item == "" && r.Problem == "") continue;
            string item = r.Problem == "name" || r.Problem == "rarity" ? "Could not read" : r.Item, key = item + "|" + r.Rarity; RaidItem i;
            if (!items.TryGetValue(key, out i)) { i = items[key] = new RaidItem { Name = item, Rarity = r.Rarity }; sum.List.Add(i); }
            i.Count++; i.Salvage += r.Salvage; i.Last = r.At; sum.Items++;
            if (!r.Salvaged) { i.Kept++; sum.Kept++; if (r.Quality > i.Quality) { i.Quality = r.Quality; i.Grade = r.Grade; } }   // the best one
        }
        return sum;
    }
    // The items that were kept, newest first.
    public static List<RaidReward> Kept(DateTime since, string account) {
        var list = new List<RaidReward>();
        lock (All) for (int i = All.Count - 1; i >= 0; i--) if (Fits(All[i], since, account) && !All[i].Salvaged && (All[i].Item != "" || All[i].Problem != "")) list.Add(All[i]);
        return list;
    }
    public static List<string> Accounts(DateTime since) {
        var names = new List<string>();
        lock (All) foreach (RaidReward r in All) if (r.At >= since && !names.Contains(r.Account)) names.Add(r.Account);
        names.Sort(StringComparer.OrdinalIgnoreCase); return names;
    }
}

// What to do with the readings of one window. A popup stays about five seconds, so it is read several times; two equal
// readings are saved once.
public class RaidEye {
    RaidReward last, best, saved; bool done; DateTime savedAt;
    // The drop to save now, or null. r is null when no popup shows.
    public RaidReward Look(RaidReward r, DateTime now) {
        RaidReward give = null;
        if (r == null) {
            if (!done && best != null) give = best;   // it closed before two readings were the same
            last = best = null; done = false;
        } else if (!done) {
            if (r.Problem == "" && last != null && last.Same == r.Same) { give = r; done = true; }
            else { if (best == null || r.Problem == "" || best.Problem != "") best = r; last = r; }
        }
        if (give == null) return null;
        // A popup that was hidden for a moment is still the same one.
        if (saved != null && saved.Same == give.Same && (now - savedAt).TotalSeconds < 12) return null;
        saved = give; savedAt = now; give.At = now;
        return give;
    }
}

public class RaidDrop { public RaidReward Reward; public byte[] Popup; }

public static class RaidWatch {
    class Game { public RaidEye Eye = new RaidEye(); public string Account = "", State = ""; public int Mark; public DateTime Changed = DateTime.UtcNow; public bool Seen; }

    static readonly object Gate = new object();
    static readonly Queue<RaidDrop> Fresh = new Queue<RaidDrop>();
    static readonly Queue<string> Notes = new Queue<string>();
    static readonly Dictionary<string, Game> Games = new Dictionary<string, Game>();
    static Dictionary<string, string> accounts = new Dictionary<string, string>();
    static Thread thread; static volatile bool stop; static string folder;
    public static int Pause = 1000;

    public static bool Running { get { return thread != null && thread.IsAlive; } }
    // client/<process>/<start> -> account, the way the manager writes it in ClientLinks.
    public static void Link(string[] clients, string[] names) {
        var map = new Dictionary<string, string>(); for (int i = 0; i < clients.Length; i++) map[clients[i]] = names[i];
        lock (Gate) accounts = map;
    }
    public static void Start(string where) {
        if (Running) return;
        folder = where; stop = false;
        thread = new Thread(Run) { IsBackground = true, Priority = ThreadPriority.BelowNormal, Name = "RaidWatch" }; thread.Start();
    }
    public static void Stop() { stop = true; if (thread != null) thread.Join(5000); }

    public static RaidDrop Next() { lock (Gate) return Fresh.Count > 0 ? Fresh.Dequeue() : null; }
    public static string NextNote() { lock (Gate) return Notes.Count > 0 ? Notes.Dequeue() : null; }
    // One line for each open game that cannot be read now: "alpha: minimized".
    public static string[] Trouble() {
        var list = new List<string>();
        lock (Gate) foreach (Game g in Games.Values) if (g.State != "") list.Add(g.Account + ": " + g.State);
        list.Sort(StringComparer.OrdinalIgnoreCase); return list.ToArray();
    }
    public static int Open { get { lock (Gate) return Games.Count; } }
    static void Note(string text) { lock (Gate) { if (Notes.Count < 50) Notes.Enqueue(text); } }

    static void Run() {
        string lastProblem = ""; DateTime trimmed = DateTime.MinValue;
        while (!stop) {
            var clock = Stopwatch.StartNew();
            if ((DateTime.UtcNow - trimmed).TotalHours >= 1) {
                trimmed = DateTime.UtcNow;
                try { RaidLog.Trim(trimmed); } catch (Exception e) { Note("Could not clear the old raids: " + e.Message); }
            }
            try { Round(); lastProblem = ""; }
            catch (Exception e) { if (e.Message != lastProblem) Note("Could not look at the games: " + e.Message); lastProblem = e.Message; }
            while (!stop && clock.ElapsedMilliseconds < Pause) Thread.Sleep(50);
        }
    }

    static void Round() {
        lock (Gate) foreach (Game g in Games.Values) g.Seen = false;
        foreach (Process p in Process.GetProcessesByName("RobloxPlayerBeta")) using (p) {
            IntPtr window; string key;
            try { window = p.MainWindowHandle; if (window == IntPtr.Zero) continue; key = "client/" + p.Id + "/" + p.StartTime.ToUniversalTime().Ticks; }
            catch (Exception) { continue; }   // it is just closing
            Game g;
            lock (Gate) {
                if (!Games.TryGetValue(key, out g)) g = Games[key] = new Game();
                g.Seen = true; string name; g.Account = accounts.TryGetValue(key, out name) ? name : "Game without an account";
            }
            string why; RaidFrame f = RaidReader.Take(window, out why); DateTime now = DateTime.UtcNow;
            if (f == null) { g.State = why; continue; }
            // A game always moves. The same picture for a minute means that Windows is not drawing it.
            int mark = 17; for (int i = 0; i < f.Px.Length; i += 97) mark = mark * 31 + f.Px[i];
            if (mark != g.Mark) { g.Mark = mark; g.Changed = now; }
            g.State = (now - g.Changed).TotalSeconds > 60 ? "its picture stands still" : "";
            RaidReward read = RaidReader.Read(f), save = g.Eye.Look(read, now);
            if (save != null) Save(save, g.Account, read != null && read.Same == save.Same ? f : null);
        }
        lock (Gate) { var gone = new List<string>(); foreach (KeyValuePair<string, Game> g in Games) if (!g.Value.Seen) gone.Add(g.Key); foreach (string key in gone) Games.Remove(key); }
    }

    // f is the picture it was read from, or null when the popup is already gone.
    static void Save(RaidReward r, string account, RaidFrame f) {
        r.Account = account;
        RaidLog.Add(r);
        byte[] popup = null;
        if (f != null) {
            if (r.Problem == "" && r.Item != "") try { SavePicture(r, f, folder); } catch (Exception e) { Note("Could not save an item's picture: " + e.Message); }
            if (!r.Salvaged || r.Problem != "") popup = Png(f.Cut(r.Panel));
        }
        lock (Gate) { if (Fresh.Count < 200) Fresh.Enqueue(new RaidDrop { Reward = r, Popup = popup }); }
    }

    static byte[] Png(Bitmap b) {
        if (b == null) return null;
        using (b) using (var file = new MemoryStream()) { b.Save(file, ImageFormat.Png); return file.ToArray(); }
    }

    // The game shows a salvaged item darker, so that picture has a name of its own and only stands in for a missing one.
    public static string PictureName(string item, string rarity, bool dark) { return Regex.Replace(item.ToUpperInvariant(), "[^A-Z0-9]", "") + "." + rarity + (dark ? ".dark" : "") + ".png"; }
    // Once for each item. A bigger window gives a sharper one.
    public static void SavePicture(RaidReward r, RaidFrame f, string where) {
        string dir = Path.Combine(where, "raid-pictures"), file = Path.Combine(dir, PictureName(r.Item, r.Rarity, r.Salvaged));
        Bitmap picture = RaidReader.ItemPicture(f, r); if (picture == null) return;
        if (File.Exists(file)) using (Image old = Image.FromFile(file)) if (old.Width >= picture.Width) { picture.Dispose(); return; }
        Directory.CreateDirectory(dir); File.WriteAllBytes(file, Png(picture));
    }
}
