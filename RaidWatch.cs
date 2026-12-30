// Looks at every open game about once a second and writes down what each won raid gave. The manager (RaidView.ps1), Raid Link
// (RaidLink.ps1) and somebody's own bot (RaidBot.ps1) start it; it runs on its own thread, so a slow answer to Telegram never makes it
// miss a popup, and it ends with its program. They share one list, and only one of them looks at the games at a time: the others follow
// the list, and one of them takes over as soon as that one closes.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;
using System.Globalization;
using System.IO;
using System.Security.Cryptography;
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
    static long readPos;
    static byte[] tailAnchor;
    static readonly Encoding Utf8NoBom = new UTF8Encoding(false);
    const int AnchorSize = 64;
    const string Clock = "yyyy-MM-ddTHH:mm:ssZ";

    public static DateTime FirstAt { get { lock (All) return All.Count > 0 ? All[0].At : DateTime.MinValue; } }

    static byte[] RollAnchor(byte[] prev, byte[] chunk, int count) {
        if (count <= 0) return prev ?? new byte[0];
        if (count >= AnchorSize) {
            byte[] next = new byte[AnchorSize];
            Buffer.BlockCopy(chunk, count - AnchorSize, next, 0, AnchorSize);
            return next;
        }
        int keepPrev = prev == null ? 0 : Math.Min(prev.Length, AnchorSize - count);
        byte[] combined = new byte[keepPrev + count];
        if (keepPrev > 0) Buffer.BlockCopy(prev, prev.Length - keepPrev, combined, 0, keepPrev);
        Buffer.BlockCopy(chunk, 0, combined, keepPrev, count);
        return combined;
    }
    static bool AnchorMatches(FileStream fs) {
        if (readPos == 0) return true;
        if (tailAnchor == null || tailAnchor.Length == 0 || fs.Length < readPos || readPos < tailAnchor.Length) return false;
        fs.Seek(readPos - tailAnchor.Length, SeekOrigin.Begin);
        byte[] buf = new byte[tailAnchor.Length];
        int got = 0;
        while (got < buf.Length) {
            int n = fs.Read(buf, got, buf.Length - got);
            if (n <= 0) return false;
            got += n;
        }
        for (int i = 0; i < buf.Length; i++) if (buf[i] != tailAnchor[i]) return false;
        return true;
    }
    static int FindLastNewline(byte[] buf) {
        for (int i = buf.Length - 1; i >= 0; i--) if (buf[i] == 0x0A) return i;
        return -1;
    }
    static byte[] ReadSlice(FileStream fs, long offset) {
        if (offset >= fs.Length) return new byte[0];
        int len = (int)(fs.Length - offset);
        byte[] buf = new byte[len];
        fs.Seek(offset, SeekOrigin.Begin);
        int got = 0;
        while (got < len) {
            int n = fs.Read(buf, got, len - got);
            if (n <= 0) break;
            got += n;
        }
        if (got == len) return buf;
        byte[] trimmed = new byte[got];
        Buffer.BlockCopy(buf, 0, trimmed, 0, got);
        return trimmed;
    }
    static bool PruneMemory(DateTime since) {
        int removed = All.RemoveAll(r => r.At < since);
        return removed > 0;
    }
    static int ParseBufferIntoAll(byte[] buf, int usable, DateTime since, out bool skipped) {
        skipped = false;
        if (usable <= 0) return 0;
        string text = Utf8NoBom.GetString(buf, 0, usable);
        string[] lines = text.Split(new string[] { "\r\n", "\n", "\r" }, StringSplitOptions.RemoveEmptyEntries);
        int added = 0;
        foreach (string rawLine in lines) {
            string line = rawLine.Length > 0 && rawLine[0] == '\uFEFF' ? rawLine.Substring(1) : rawLine;
            if (line.Length == 0) continue;
            RaidReward r = Parse(line);
            if (r == null || r.At < since) { skipped = true; continue; }
            All.Add(r); added++;
            if (r.Problem == "") RaidReader.Learn(r.Item);
        }
        return added;
    }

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
            path = file; All.Clear(); readPos = 0; tailAnchor = null;
            if (!File.Exists(file)) return;
            byte[] buf;
            using (var fs = new FileStream(file, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete)) {
                buf = ReadSlice(fs, 0);
            }
            bool old;
            ParseBufferIntoAll(buf, buf.Length, since, out old);
            if (old) Rewrite();
            else { readPos = buf.Length; tailAnchor = RollAnchor(null, buf, buf.Length); }
        }
    }
    // Strictly read-only load: never rewrites the file and never blocks a writer. Skips any incomplete trailing line without '\n'.
    public static void LoadReadOnly(string file, DateTime since) {
        lock (All) {
            path = file; All.Clear(); readPos = 0; tailAnchor = null;
            if (!File.Exists(file)) return;
            byte[] buf;
            using (var fs = new FileStream(file, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete)) {
                buf = ReadSlice(fs, 0);
            }
            int lastNl = FindLastNewline(buf);
            int usable = lastNl >= 0 ? lastNl + 1 : 0;
            bool ignored;
            ParseBufferIntoAll(buf, usable, since, out ignored);
            readPos = usable;
            tailAnchor = RollAnchor(null, buf, usable);
        }
    }
    // Strictly read-only incremental sync: reads only newly appended complete lines, or reloads if the file was rewritten/trimmed.
    public static bool SyncNew(string file, DateTime since) {
        lock (All) {
            if (!string.Equals(path, file, StringComparison.OrdinalIgnoreCase)) {
                LoadReadOnly(file, since);
                return true;
            }
            if (!File.Exists(file)) {
                bool had = All.Count > 0;
                All.Clear(); readPos = 0; tailAnchor = null;
                return had;
            }
            bool needReload = false;
            byte[] buf = null;
            using (var fs = new FileStream(file, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete)) {
                if (fs.Length < readPos || (readPos > 0 && !AnchorMatches(fs))) {
                    needReload = true;
                } else if (fs.Length > readPos) {
                    buf = ReadSlice(fs, readPos);
                }
            }
            if (needReload) {
                LoadReadOnly(file, since);
                return true;
            }
            if (buf == null) return PruneMemory(since);
            int lastNl = FindLastNewline(buf);
            if (lastNl < 0) return PruneMemory(since);
            int usable = lastNl + 1;
            bool ignored;
            int added = ParseBufferIntoAll(buf, usable, since, out ignored);
            readPos += usable;
            tailAnchor = RollAnchor(tailAnchor, buf, usable);
            bool pruned = PruneMemory(since);
            return added > 0 || pruned;
        }
    }
    static void Rewrite() {
        var text = new StringBuilder(); foreach (RaidReward r in All) text.Append(Write(r)).Append("\r\n");
        byte[] bytes = Utf8NoBom.GetBytes(text.ToString());
        string tmp = path + "." + Process.GetCurrentProcess().Id + ".tmp";
        File.WriteAllBytes(tmp, bytes);
        try {
            for (int attempt = 0; ; attempt++) {
                try {
                    if (File.Exists(path)) File.Replace(tmp, path, null); else File.Move(tmp, path);
                    break;
                } catch (Exception e) {
                    if ((e is IOException || e is UnauthorizedAccessException) && attempt < 5) { Thread.Sleep(25); continue; }
                    throw;
                }
            }
            readPos = bytes.Length;
            tailAnchor = RollAnchor(null, bytes, bytes.Length);
        } catch {
            try { if (File.Exists(tmp)) File.Delete(tmp); } catch { }
            throw;
        }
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
        lock (All) {
            All.Add(r);
            if (path != null) {
                byte[] bytes = Utf8NoBom.GetBytes(Write(r) + "\r\n");
                for (int attempt = 0; ; attempt++) {
                    try {
                        using (var fs = new FileStream(path, FileMode.OpenOrCreate, FileAccess.Write, FileShare.ReadWrite | FileShare.Delete)) {
                            long before = fs.Seek(0, SeekOrigin.End);
                            fs.Write(bytes, 0, bytes.Length);
                            fs.Flush();
                            if (before == readPos) {
                                tailAnchor = RollAnchor(tailAnchor, bytes, bytes.Length);
                                readPos = before + bytes.Length;
                            }
                        }
                        break;
                    } catch (Exception e) {
                        if ((e is IOException || e is UnauthorizedAccessException) && attempt < 5) { Thread.Sleep(25); continue; }
                        throw;
                    }
                }
            }
        }
        if (r.Problem == "") RaidReader.Learn(r.Item);
    }
    // True if the exact same drop for the same account was already logged within windowSeconds (prevents handoff duplicates).
    public static bool HasRecentSame(RaidReward r, int windowSeconds) {
        if (r == null) return false;
        lock (All) {
            for (int i = All.Count - 1; i >= 0; i--) {
                RaidReward e = All[i];
                double delta = (r.At - e.At).TotalSeconds;
                if (i < All.Count - 50 && delta > windowSeconds) break;
                if (Math.Abs(delta) <= windowSeconds && string.Equals(e.Account, r.Account, StringComparison.Ordinal) && e.Same == r.Same) return true;
            }
        }
        return false;
    }

    public static string LastLine { get { lock (All) return All.Count > 0 ? Write(All[All.Count - 1]) : ""; } }
    // What was written behind this line, oldest first. When the line is not there any more, its time decides; without a line it is everything.
    public static List<RaidReward> After(string line, DateTime since, int most) {
        var list = new List<RaidReward>(); RaidReward mark = string.IsNullOrEmpty(line) ? null : Parse(line);
        lock (All) {
            int i = mark == null ? 0 : All.Count;
            while (i > 0 && !(Math.Abs((All[i - 1].At - mark.At).TotalSeconds) < 1 && Write(All[i - 1]) == line)) i--;
            bool gone = mark != null && i == 0;
            for (; i < All.Count && list.Count < most; i++) if (All[i].At >= since && !(gone && All[i].At < mark.At.AddSeconds(1))) list.Add(All[i]);
        }
        return list;
    }
    // Two lists of the same games become one. Both programs saw the same popup within its five seconds, and an account needs more than
    // ten for a raid, so that is one raid: older's reading stays, because the bot has that one. Returns the lines that only file had.
    public static List<string> Merge(string file, string older, DateTime since) {
        var only = new List<string>();
        lock (All) {
            LoadReadOnly(older, since); var mine = System.Linq.Enumerable.ToList(System.Linq.Enumerable.OrderBy(All, r => r.At));
            LoadReadOnly(file, since); var theirs = System.Linq.Enumerable.ToList(System.Linq.Enumerable.OrderBy(All, r => r.At));
            var used = new bool[mine.Count]; int from = 0; All.Clear();
            foreach (RaidReward r in theirs) {
                while (from < mine.Count && (r.At - mine[from].At).TotalSeconds > SamePopup) from++;
                int same = -1;
                for (int i = from; i < mine.Count && (mine[i].At - r.At).TotalSeconds <= SamePopup; i++) if (!used[i] && IsSameRaid(mine[i], r)) { same = i; break; }
                if (same < 0) { All.Add(r); only.Add(Write(r)); continue; }
                used[same] = true; All.Add(mine[same].Problem != "" && r.Problem == "" ? r : mine[same]);
            }
            for (int i = 0; i < mine.Count; i++) if (!used[i]) All.Add(mine[i]);
            var sorted = System.Linq.Enumerable.ToList(System.Linq.Enumerable.OrderBy(All, r => r.At)); All.Clear(); All.AddRange(sorted);
            Rewrite();
        }
        return only;
    }
    const int SamePopup = 6;
    // One of the two may not have known yet which account the game belongs to.
    static bool IsSameRaid(RaidReward a, RaidReward b) { return a.Account == b.Account || ((a.Account == RaidWatch.NoAccount || b.Account == RaidWatch.NoAccount) && a.Same == b.Same); }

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
    static Thread thread; static volatile bool stop, preferBot, ownsWatchLock; static string folder; static string[] yieldConfigs;
    public static int Pause = 1000;
    public static string GameName = "RobloxPlayerBeta";   // the process of a game; the tests have a pretend one
    public const string NoAccount = "Game without an account";

    static string Sha1Hex(string text) {
        using (var sha = SHA1.Create()) {
            return BitConverter.ToString(sha.ComputeHash(Encoding.UTF8.GetBytes(text))).Replace("-", "");
        }
    }
    static string FolderHash(string where) {
        string norm = Path.GetFullPath(where).TrimEnd('\\', '/').ToLowerInvariant();
        return Sha1Hex(norm).Substring(0, 16);
    }
    public static string WatchMutexName(string where) { return "Local\\MultiRoblox-RaidWatch-" + FolderHash(where); }
    public static string BotWatchMutexName(string where) { return "Local\\MultiRoblox-RaidBotWatch-" + FolderHash(where); }
    public static string BotAwareMutexName(string where) { return "Local\\MultiRoblox-RaidBotAware-" + FolderHash(where); }
    public static string OldBotLockName(string configPath) { return "RaidBot-" + Sha1Hex(configPath.ToLowerInvariant()); }
    // Null when a program that runs as administrator has it.
    static Mutex OpenLock(string name) { try { return new Mutex(false, name); } catch (UnauthorizedAccessException) { return null; } }
    static bool MutexExists(string name) {
        Mutex m = null;
        try { m = Mutex.OpenExisting(name); return true; }
        catch (WaitHandleCannotBeOpenedException) { return false; }
        catch (UnauthorizedAccessException) { return true; }
        catch { return false; }
        finally { if (m != null) m.Dispose(); }
    }
    // True when Raid Link or a Raid Bot is actively watching this folder (or an older pre-update bot holds its lock mutex).
    // A newer bot waiting for a token holds BotAwareMutexName without BotWatchMutexName, so it returns false.
    public static bool BotActive(string where, string[] legacyBotConfigs) {
        if (string.IsNullOrEmpty(where)) return false;
        if (MutexExists(BotWatchMutexName(where))) return true;
        if (MutexExists(BotAwareMutexName(where))) return false;
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        string defaultCfg = Path.Combine(where, "config.raidbot.json");
        if (seen.Add(Path.GetFullPath(defaultCfg)) && MutexExists(OldBotLockName(defaultCfg))) return true;
        if (legacyBotConfigs != null) {
            foreach (string cfg in legacyBotConfigs) {
                if (string.IsNullOrEmpty(cfg)) continue;
                string full = Path.GetFullPath(cfg);
                if (seen.Add(full) && MutexExists(OldBotLockName(full))) return true;
            }
        }
        return false;
    }

    public static bool Running { get { return thread != null && thread.IsAlive; } }
    public static bool Watching { get { return Running && ownsWatchLock; } }
    // client/<process>/<start> -> account, the way the manager writes it in ClientLinks.
    public static void Link(string[] clients, string[] names) {
        var map = new Dictionary<string, string>(); for (int i = 0; i < clients.Length; i++) map[clients[i]] = names[i];
        lock (Gate) accounts = map;
    }
    public static void Start(string where) { Start(where, false, null); }
    public static void Start(string where, bool isBot) { Start(where, isBot, null); }
    public static void Start(string where, bool isBot, string[] legacyBotConfigs) {
        if (Running) return;
        folder = where; preferBot = isBot; yieldConfigs = legacyBotConfigs; ownsWatchLock = false; stop = false;
        thread = new Thread(Run) { IsBackground = true, Priority = ThreadPriority.BelowNormal, Name = "RaidWatch" }; thread.Start();
    }
    // Raid Link kept a list of its own before (older). Puts it into the one of this folder and returns the lines that only that one had.
    // Null when somebody else keeps on looking at the games, because then nobody but them may write there. The manager makes way for this.
    public static List<string> TakeIn(string where, string older, int wait) {
        Mutex bot = OpenLock(BotWatchMutexName(where)), watch = OpenLock(WatchMutexName(where)); bool held = false;
        try {
            try { held = watch != null && watch.WaitOne(wait); } catch (AbandonedMutexException) { held = true; }
            return held ? RaidLog.Merge(Path.Combine(where, "raid-rewards.txt"), older, DateTime.UtcNow.AddDays(-RaidLog.Days)) : null;
        } finally {
            if (held) watch.ReleaseMutex();
            if (watch != null) watch.Dispose();
            if (bot != null) bot.Dispose();
        }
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

    // Reads what another program has written in the list. seen is the last line that is known here; null at the start, when nothing is news.
    static void Follow(string logPath, ref string seen) {
        RaidLog.SyncNew(logPath, DateTime.UtcNow.AddDays(-RaidLog.Days));
        if (seen != null) foreach (RaidReward r in RaidLog.After(seen, DateTime.UtcNow.AddMinutes(-2), 200)) lock (Gate) { if (Fresh.Count < 200) Fresh.Enqueue(new RaidDrop { Reward = r }); }
        seen = RaidLog.LastLine;
    }

    static void Run() {
        string lastProblem = "", lastCamera = "", seen = null; DateTime trimmed = DateTime.MinValue;
        string logPath = Path.Combine(folder, "raid-rewards.txt");
        Mutex botWatch = null, watchLock = null; bool held = false;
        try {
            if (preferBot) botWatch = OpenLock(BotWatchMutexName(folder));
            while (!stop) {
                var clock = Stopwatch.StartNew();
                bool makeWay = !preferBot && BotActive(folder, yieldConfigs);
                if (makeWay && held) {
                    seen = RaidLog.LastLine;
                    try { watchLock.ReleaseMutex(); } catch { }
                    held = false; ownsWatchLock = false; RaidCamera.Close();
                    lock (Gate) Games.Clear();
                }
                if (!makeWay && !held) {
                    if (watchLock == null) watchLock = OpenLock(WatchMutexName(folder));
                    try { held = watchLock != null && watchLock.WaitOne(200); }
                    catch (AbandonedMutexException) { held = true; }
                    if (held) {
                        ownsWatchLock = true; trimmed = DateTime.MinValue;
                        lock (Gate) Games.Clear();
                    }
                }
                if (!held || seen == null || trimmed == DateTime.MinValue) {
                    try { Follow(logPath, ref seen); if (!held) lastProblem = ""; }
                    catch (Exception e) { if (e.Message != lastProblem) Note("Could not read saved raids: " + e.Message); lastProblem = e.Message; }
                }
                if (!held) {
                    while (!stop && clock.ElapsedMilliseconds < Pause) Thread.Sleep(50);
                    continue;
                }
                if ((DateTime.UtcNow - trimmed).TotalHours >= 1) {
                    trimmed = DateTime.UtcNow;
                    try { RaidLog.Trim(trimmed); } catch (Exception e) { Note("Could not clear the old raids: " + e.Message); }
                }
                try {
                    Round(); lastProblem = "";
                    if (RaidCamera.Problem != "" && lastCamera == "") Note("Windows gives no picture of the games: " + RaidCamera.Problem);
                    lastCamera = RaidCamera.Problem;
                }
                catch (Exception e) { if (e.Message != lastProblem) Note("Could not look at the games: " + e.Message); lastProblem = e.Message; }
                while (!stop && clock.ElapsedMilliseconds < Pause) Thread.Sleep(50);
            }
        } finally {
            ownsWatchLock = false; RaidCamera.Close();
            if (held && watchLock != null) { try { watchLock.ReleaseMutex(); } catch { } }
            if (watchLock != null) watchLock.Dispose();
            if (botWatch != null) botWatch.Dispose();
            lock (Gate) Games.Clear();
        }
    }

    static void Round() {
        var windows = new List<IntPtr>();
        lock (Gate) foreach (Game g in Games.Values) g.Seen = false;
        foreach (Process p in Process.GetProcessesByName(GameName)) using (p) {
            IntPtr window; string key;
            try { window = p.MainWindowHandle; if (window == IntPtr.Zero) continue; key = "client/" + p.Id + "/" + p.StartTime.ToUniversalTime().Ticks; }
            catch (Exception) { continue; }   // it is just closing
            Game g;
            lock (Gate) {
                if (!Games.TryGetValue(key, out g)) g = Games[key] = new Game();
                g.Seen = true; string name; g.Account = accounts.TryGetValue(key, out name) ? name : NoAccount;
            }
            windows.Add(window); string why; RaidFrame f = RaidReader.Take(window, out why); DateTime now = DateTime.UtcNow;
            if (f == null) { g.State = why; continue; }
            // A game always moves. The same picture for a minute means that Windows is not drawing it.
            int mark = 17; for (int i = 0; i < f.Px.Length; i += 97) mark = mark * 31 + f.Px[i];
            if (mark != g.Mark) { g.Mark = mark; g.Changed = now; }
            g.State = (now - g.Changed).TotalSeconds > 60 ? "its picture stands still" : "";
            RaidReward read = RaidReader.Read(f), save = g.Eye.Look(read, now);
            if (save != null) Save(save, g.Account, read != null && read.Same == save.Same ? f : null);
        }
        RaidCamera.Keep(windows);
        lock (Gate) { var gone = new List<string>(); foreach (KeyValuePair<string, Game> g in Games) if (!g.Value.Seen) gone.Add(g.Key); foreach (string key in gone) Games.Remove(key); }
    }

    // f is the picture it was read from, or null when the popup is already gone.
    static void Save(RaidReward r, string account, RaidFrame f) {
        r.Account = account;
        if (RaidLog.HasRecentSame(r, 12)) return;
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
