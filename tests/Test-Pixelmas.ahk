#Requires AutoHotkey v2.0
#SingleInstance Off
#NoTrayIcon
#Include ..\BossLabels.ahk
#Include ..\RaidLabels.ahk
#Include ..\Vision.ahk
#Include ..\Raids.ahk
#Include ..\Pixelmas.ahk

; The word under RAID BOSS in a normal raid, copied from the game.
Labels["testAbyss"] := ["011000111100101101110011100","010100100100101101010010100","100110100100101011000010000","100110100100010011001111001","111110100100010001100101001","100110111100010001110011110"]

; A pretend game that redraws after every click. Never captures the screen or moves the mouse.
class Fixture extends Frame {
    __New(w, h) {
        this.x := this.y := 0, this.w := w, this.h := h
        this.pixels := Buffer(w*h*4,0), this.data := this.pixels.Ptr
    }
    Box(x1,y1,x2,y2,c) {
        x1 := Round(x1), x2 := Round(x2), y := Round(y1)
        while y <= y2 {
            x := x1
            while x <= x2
                NumPut("uint",c,this.pixels,4*(y*this.w+x++))
            y++
        }
        return this
    }
    ; Lettering, each sample pixel drawn n x n.
    Draw(key,x,y,c := 0xffffff,n := 1) {
        for i,row in Labels[key]
            loop parse row
                if A_LoopField = "1"
                    this.Box(x+(A_Index-1)*n, y+(i-1)*n, x+A_Index*n-1, y+i*n-1, c)
        return this
    }
}

; s.at: waves, blank, raid, popup, other popup or panel. s.tab: raid or presents. s.level: 1 to 4.
; s.boss: the word under RAID BOSS, a label or "". s.confirm: LEAVE RAID was clicked once.
Draw(s) {
    f := Fixture(W,H), cx := W/2, k := scale, n := W > 1500 ? 2 : 1
    top := H > W ? Round(H*.265) : Round(68*k)
    if s.at = "waves" || s.at = "raid"
        if s.button
            f.Box(W*.887,H*.7,W*.992,H*.905,0x438FD6).Draw("pixelmas",Round(W*.893),Round(H*.78),,n)
    if s.at = "waves"
        f.Draw("wave",Round(W*.48),Round(H*.035),0xffcc00,n).Draw("side",Round(W*.02),Round(H*.2),,n)
    if s.at = "raid" {
        x := Round(W*.4), y := Round(H*.19)
        f.Draw("raidHud",Round(W*.45),Round(H*.035),0xffcc00,n)
        f.Box(x-15*n,y-8*n,x+111*n,y+18*n,0xC93B43)
        if !s.confirm
            f.Draw("leave",x,y,,n)
        if s.boss != ""
            f.Draw(s.boss,Round(W*.45)-49*n,Round(H*.035)+25*n,0x968CAF,n)
    }
    if s.at = "popup" {
        b := 328*k, y := top+40*k
        f.Box(cx-b/2,y,cx+b/2,y+.12*b,0xDCB53C)
        for side in [-1,1]
            f.Box(cx+(side*.2455-.215)*b, y+.915*b, cx+(side*.2455+.215)*b, y+1.015*b, side < 0 ? 0x438FD6 : 0xC93B43)
    }
    if s.at = "other popup" {
        f.Box(W*.3,H*.17,W*.7,H*.23,0xDCB53C)
        f.Box(W*.27,H*.71,W*.46,H*.78,0xC93B43).Box(W*.54,H*.71,W*.73,H*.78,0x6A6580)
    }
    if s.at = "panel" {
        P(x1,y1,x2,y2,c) => f.Box(cx+x1*k,top+y1*k,cx+x2*k,top+y2*k,c)
        P(-168,0,168,30,0xBA223E)
        P(285,10,323,48,0xC93B43)
        P(-122,81,-46,118,s.tab = "raid" ? 0xCD2345 : 0x224757)
        if s.tab = "raid" {
            P(26,128,256,163,[0x51817A,0x93396D,0x6D42AE,0x6D42AE][s.level])
            P(265,126,296,366,[0xD63B5C,0x8F4CD6,0x5C5471,0x8F4CD6][s.level])
            P(-296,375,-106,412,0xD6B03B)
        }
    }
    return f
}

Capture(id) => Draw(game)
Press(id,f,p) {
    global clicks
    k := scale, dx := (p.x-W/2)/k, dy := (p.y-(H > W ? Round(H*.265) : Round(68*k)))/k
    hit := "?"
    if game.at = "panel" {
        if dx > 285 && dx < 323 && dy > 10 && dy < 48
            hit := "close"
        else if dx > -122 && dx < -46 && dy > 81 && dy < 118
            hit := "tab"
        else if dx > 265 && dx < 296 && dy > 126 && dy < 366
            hit := "next"
        else if dx > -296 && dx < -106 && dy > 375 && dy < 412
            hit := "solo"
    } else if game.at = "other popup" {
        if p.x > W*.54 && p.x < W*.73 && p.y > H*.71 && p.y < H*.78
            hit := "leave"
    } else if game.at = "raid" && p.x > W*.38 && p.x < W*.54 && p.y > H*.17 && p.y < H*.23 {
        hit := "leave"
    } else if p.x > W*.887 && p.x < W*.992 && p.y > H*.7 && p.y < H*.905
        hit := "menu"
    clicks .= hit " "
    if game.ignore = hit {   ; swallow the first click, or all of them
        if --game.swallow = 0
            game.ignore := ""
        return
    }
    switch hit {
        case "menu": game.at := "panel"
        case "close": game.at := game.under
        case "tab": game.tab := "raid"
        case "next": game.level := Min(3,game.level+1)
        case "solo": game.at := "raid", game.boss := "blizzardS"
        case "leave":
            if game.at = "raid" && !game.confirm   ; the game asks to tap again
                game.confirm := true
            else
                game.at := "waves", game.confirm := false
    }
}

Check(name,code,expected,changes*) {
    global game, clicks, count
    ; Every check waits in real time, so two copies of this script each run every other one.
    if part && Mod(++count,2) != part-1
        return
    game := {at:"waves", under:"waves", tab:"presents", level:1, button:true, ignore:"", swallow:0, boss:"blizzardS", confirm:false}
    for c in changes
        for key, value in c.OwnProps()
            game.%key% := value
    clicks := ""
    got := EnterPixelmas(0)
    if got != code || Trim(clicks) != expected
        throw Error(name ": expected " code " [" expected "], got " got " [" Trim(clicks) "]")
}

try {
    size := StrSplit(A_Args[1],"x"), W := Integer(size[1]), H := Integer(size[2])
    scale := W > 1500 ? 1.914 : W/928
    part := A_Args.Length > 1 ? Integer(A_Args[2]) : 0, count := 0   ; 1 or 2 for half of the checks, 0 for all
    clicks := "", game := ""
    Check("from Presents",50,"menu tab next next solo")
    Check("Blizzard remembered",50,"menu solo",{tab:"raid",level:3})
    Check("Nightmare remembered",50,"menu next solo",{tab:"raid",level:2})
    Check("in a raid",51,"",{at:"raid"})
    Check("raid just cleared",51,"",{at:"popup"})
    Check("panel left open over a raid",51,"close",{at:"panel",under:"raid",tab:"raid",level:3})
    ; Any other raid is left first, but only while the event is there to switch to.
    Check("in another raid",50,"leave leave menu tab next next solo",{at:"raid",boss:"testAbyss"})
    if W > 940 && W < 1500   ; waits out the Auto Raid countdown, once is enough
        Check("another raid over, Auto Raid off",50,"leave menu solo",{at:"other popup",tab:"raid",level:3,button:true})
    Check("panel left open over another raid",50,"close leave leave menu solo",{at:"panel",under:"raid",tab:"raid",level:3,boss:"testAbyss"})
    Check("another raid, event over",53,"",{at:"raid",boss:"testAbyss",button:false})
    Check("raid that cannot be read",58,"",{at:"raid",boss:""})
    if W < 940   ; three slow tries, once is enough
        Check("another raid, LEAVE does nothing",57,"leave leave leave leave leave leave",{at:"raid",boss:"testAbyss",ignore:"leave",swallow:99})
    Check("not on waves",52,"",{at:"blank"})
    Check("event over",53,"",{button:false})
    Check("first menu click ignored",50,"menu menu tab next next solo",{ignore:"menu",swallow:1})
    Check("first arrow click ignored",50,"menu tab next next next solo",{ignore:"next",swallow:1})
    ; Nothing may be started unless Blizzard is on screen.
    Check("menu never opens",54,"menu menu",{ignore:"menu",swallow:9})
    Check("tab never opens",55,"menu tab tab close",{ignore:"tab",swallow:9})
    Check("arrow never works",55,"menu tab next next close",{ignore:"next",swallow:9})
    Check("unknown difficulty",55,"menu close",{tab:"raid",level:4})
    if W < 1500   ; waits out the whole raid check, once is enough
        Check("solo does nothing",56,"menu solo close",{tab:"raid",level:3,ignore:"solo",swallow:9})
    ; A due Boss Rush leaves through the popup's LEAVE, not STOP AUTO.
    game := {at:"popup",button:true,confirm:false,boss:""}
    p := RaidClearedLeave(Draw(game))
    if !p || Abs(p.x-(W/2-.2455*328*scale)) > 3
        throw Error("LEAVE missed on the cleared popup")
    for at in ["waves","raid","panel","blank"]
        if RaidClearedLeave(Draw({at:at,button:true,tab:"raid",level:3,confirm:false,boss:"blizzardS"}))
            throw Error("LEAVE seen on " at)
    FileAppend("Pixelmas checks passed at " A_Args[1] (part ? ", part " part : "") "`n","*")
    ExitApp 0
} catch as err {
    FileAppend(A_Args[1] " line " err.Line ": " err.Message "`n","*")
    ExitApp 1
}
