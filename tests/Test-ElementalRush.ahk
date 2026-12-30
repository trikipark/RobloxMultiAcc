#Requires AutoHotkey v2.0
#SingleInstance Off
#NoTrayIcon
#Include ..\BossLabels.ahk
#Include ..\RaidLabels.ahk
#Include ..\Vision.ahk
#Include ..\Raids.ahk
#Include ..\ElementalRush.ahk

class Fixture extends Frame {
    __New(w, h) {
        this.x := this.y := 0, this.w := w, this.h := h
        this.pixels := Buffer(w * h * 4, 0), this.data := this.pixels.Ptr
    }
    Box(x1, y1, x2, y2, c) {
        x1 := Max(0, Round(x1)), x2 := Min(this.w - 1, Round(x2))
        y := Max(0, Round(y1)), yEnd := Min(this.h - 1, Round(y2))
        while y <= yEnd {
            x := x1
            while x <= x2
                NumPut("uint", c, this.pixels, 4 * (y * this.w + x++))
            y++
        }
        return this
    }
}

Draw(s) {
    f := Fixture(W, H), cx := W / 2, bw := Round(342 * scale), by := Round(138 * scale)
    if s.at = "waves" {
        return f.Box(W * 0.3, H * 0.03, W * 0.7, H * 0.09, 0xDCB53C)
    }
    if s.at = "raidCleared" {
        ; Gold banner with red STOP AUTO (left) and slate LEAVE (right) — must NOT match Elemental Rush.
        f.Box(cx - bw / 2, by, cx + bw / 2, by + 0.12 * bw, 0xDCB53C)
        f.Box(cx - 0.55 * bw, by + 0.64 * bw, cx - 0.05 * bw, by + 0.74 * bw, 0xC93B43)
        f.Box(cx + 0.05 * bw, by + 0.64 * bw, cx + 0.55 * bw, by + 0.74 * bw, 0x6A6580)
        return f
    }
    if s.at = "inFight" {
        return f.Box(cx - 0.25 * bw, by + 0.1 * bw, cx + 0.25 * bw, by + 0.25 * bw, 0xC93B43)
    }
    ; Victory (gold) or Defeated (red) banner + 3 buttons
    bannerColor := s.at = "victory" ? 0xDCB53C : 0xC93B43
    f.Box(cx - bw / 2, by, cx + bw / 2, by + 0.12 * bw, bannerColor)
    f.Box(cx - 0.56 * bw, by + 0.63 * bw, cx - 0.26 * bw, by + 0.74 * bw, 0xD48022)
    f.Box(cx - 0.16 * bw, by + 0.63 * bw, cx + 0.16 * bw, by + 0.74 * bw, 0x7D54D5)
    f.Box(cx + 0.26 * bw, by + 0.63 * bw, cx + 0.56 * bw, by + 0.74 * bw, 0x329F66)
    if s.at = "victory" && s.wideNoKeys {
        ; Wide gold line 2 simulating "NO FREE WINS LEFT - YOU NEED AN ELEMENTAL KEY"
        y0 := by + 0.848 * bw, y1 := by + 0.868 * bw
        f.Box(cx - 0.61 * bw, y0, cx + 0.61 * bw, y1, 0xE6C84C)
    } else if s.at = "victory" {
        ; Narrow gold line 2 simulating "A WIN USES 1 KEY - YOU HAVE 646"
        y0 := by + 0.848 * bw, y1 := by + 0.868 * bw
        f.Box(cx - 0.44 * bw, y0, cx + 0.44 * bw, y1, 0xE6C84C)
    }
    if s.redNotice {
        f.Box(cx - 0.52 * bw, by + 1.02 * bw, cx + 0.52 * bw, by + 1.08 * bw, 0xDC3C3C)
    }
    return f
}

Capture(id) => Draw(game)
Press(id, f, p) {
    global clicks, game
    cx := W / 2, bw := Round(342 * scale), by := Round(138 * scale)
    if p.x > cx - 0.56 * bw && p.x < cx - 0.26 * bw && p.y > by + 0.63 * bw && p.y < by + 0.74 * bw
        hit := "retry"
    else
        hit := "?"
    clicks .= hit " "
    if game.ignoreCount > 0 {
        game.ignoreCount--
        if game.showRedOnIgnore
            game.redNotice := true
        return
    }
    game.at := "inFight"
    game.wideNoKeys := false
    game.redNotice := false
}

Check(name, expectedCode, expectedClicks, changes*) {
    global game, clicks
    game := {at: "victory", wideNoKeys: false, redNotice: false, ignoreCount: 0, showRedOnIgnore: false}
    for c in changes
        for key, value in c.OwnProps()
            game.%key% := value
    clicks := ""
    got := RunElementalRush(0)
    if got != expectedCode || Trim(clicks) != expectedClicks
        throw Error(name ": expected " expectedCode " [" expectedClicks "], got " got " [" Trim(clicks) "]")
}

try {
    size := StrSplit(A_Args[1], "x"), W := Integer(size[1]), H := Integer(size[2])
    scale := W > 1500 ? 1.9 : W / 959
    game := "", clicks := ""
    ; Skip real WinActive/WinGetProcessName checks by calling via a thin wrapper? Wait: RunElementalRush checks WinActive(id).
    ; Override WinActive and WinGetProcessName? In AHK v2, built-ins cannot be shadowed inside a function unless declared in this script.
    Check("victory with keys", 60, "retry", {at: "victory"})
    Check("defeated", 61, "retry", {at: "defeated"})
    Check("victory out of keys pre-click", 62, "", {at: "victory", wideNoKeys: true})
    Check("victory red notice after click", 62, "retry", {at: "victory", ignoreCount: 9, showRedOnIgnore: true})
    Check("first click ignored, second succeeds", 60, "retry retry", {at: "victory", ignoreCount: 1})
    Check("all clicks ignored", 63, "retry retry", {at: "victory", ignoreCount: 9})
    Check("waves ignored", 64, "", {at: "waves"})
    Check("raid cleared ignored", 64, "", {at: "raidCleared"})
    Check("in-fight ignored", 64, "", {at: "inFight"})
    FileAppend("ElementalRush AHK checks passed at " A_Args[1] "`n", "*")
    ExitApp 0
} catch as err {
    FileAppend(A_Args[1] " line " err.Line ": " err.Message "`n", "*")
    ExitApp 1
}

WinActive(id) => 1
WinGetProcessName(id) => "RobloxPlayerBeta.exe"
FocusCaption(id) => 0
