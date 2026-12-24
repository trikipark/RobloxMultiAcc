#Requires AutoHotkey v2.0
#SingleInstance Off
#NoTrayIcon
#Include ..\BossLabels.ahk
#Include ..\RaidLabels.ahk
#Include ..\Vision.ahk
#Include ..\Raids.ahk

; Simulate a 944 x 599 client without capturing the screen or sending input.
class Fixture extends Frame {
    __New(w := 944, h := 599) {
        this.x := this.y := 0
        this.w := w, this.h := h
        this.pixels := Buffer(this.w*this.h*4,0)
        this.data := this.pixels.Ptr
    }
    Pixel(x,y,c) {
        NumPut("uint",c,this.pixels,4*(y*this.w+x))
        return this
    }
    Draw(key,x,y,c := 0xffffff,width := 0) {
        for i,row in Labels[key] {
            if !width
                width := StrLen(row)
            loop width
                if SubStr(row,1+Floor((A_Index-.5)*StrLen(row)/width),1) = "1"
                    this.Pixel(x+A_Index-1,y+i-1,c)
        }
        return this
    }
}

Panel(boss,level) {
    f := Fixture().Draw("raidTitle",407,53).Draw("solo",165,437).Draw("autoOn",424,485)
    f.Pixel(138+116*(boss-1),97,0xd63b5c).Pixel(379,486,0x4cb95c)
    f.Pixel(858,143,[0xd63b5c,0x8f4cd6,0x60587a][level])
    if level = 3
        f.Draw("abyss",508,121)
    return f
}

Capture(id) => queue.RemoveAt(1)
Press(id,f,p) {
    global clicks
    clicks .= p.key ":" p.x "," p.y " "
}
AssertRun(ok,expected) {
    global clicks
    if !ok || queue.Length || clicks != expected
        throw Error("Expected " expected " but got " clicks " with " queue.Length " frames left")
    clicks := ""
}

try {
    clicks := ""
    ; A loss can reset any counter to 1. Simulate centered counters with
    ; taller digits and both gold edges of the HUD in the search area.
    for waveCount in [1,9,10,51,99,100,110,999,1000,9999,10000,99999,100000,1] {
        x := 430-8*StrLen(waveCount)
        wide := Fixture().Draw("wave",x,23,0xffcc00,59)
        loop 24 {
            wide.Pixel(340,16+A_Index,0xffcc00)
            wide.Pixel(578,16+A_Index,0xffcc00)
        }
        loop StrLen(waveCount) {
            digitX := x+78+(A_Index-1)*16
            loop 17
                wide.Pixel(digitX,20+A_Index,0xffcc00)
        }
        found := WaveHud(wide)
        if !found || found.x != x+29
            throw Error("Wave heading missed at counter " waveCount)
    }
    queue := [Fixture()]
    AssertRun(RunRaid(0,1)=31,"")
    wave := Fixture().Draw("wave",454,21,0xffcc00).Draw("side",26,104)
    playMenu := Fixture().Draw("start",535,355).Draw("view",342,355)
    hud := Fixture().Draw("raidHud",424,21,0xffcc00).Draw("leave",378,115)
    shiftedHud := Fixture().Draw("raidHud",400,23,0xf5d570).Draw("leave",358,119).Draw("autoOn",479,119)
    micHud := Fixture().Draw("raidHud",432,21,0xf5d570).Draw("leave",386,115).Draw("autoOn",508,115)
    farLeftHud := Fixture().Draw("raidHud",345,24,0xf5d570).Draw("leave",310,120).Draw("autoOn",428,120)
    ; Shifted-down HUD with full gold borders, RANKS/REWARDS badges, pale cream-gold text,
    ; and gold damage counter right below RAID BOSS (must not bridge RAID BOSS to right border).
    lowHud := Fixture().Draw("raidHud",440,34,0xecd09d).Draw("leave",395,142).Draw("autoOn",515,142)
    loop 48 {
        lowHud.Pixel(385,20+A_Index,0xe8b848).Pixel(615,20+A_Index,0xe8b848)
    }
    loop 230 {
        farLeftHud.Pixel(295+A_Index,12,0xffcc00)
        lowHud.Pixel(385+A_Index,21,0xe8b848).Pixel(385+A_Index,67,0xe8b848)
    }
    ; Gold damage counter below RAID BOSS extending near right border
    loop 8 {
        yRow := 52 + A_Index
        loop 85
            lowHud.Pixel(520+A_Index,yRow,0xf0a828)
    }
    loop 24 {
        shiftedHud.Pixel(348,16+A_Index,0xffcc00).Pixel(588,16+A_Index,0xffcc00)
        micHud.Pixel(380,16+A_Index,0xffcc00).Pixel(605,16+A_Index,0xffcc00)
        farLeftHud.Pixel(295,16+A_Index,0xffcc00).Pixel(525,16+A_Index,0xffcc00)
    }
    ; Tall 2-account window (944x993): LEAVE RAID sits higher as a fraction (~13% height).
    tallHud := Fixture(944,993).Draw("raidHud",430,28,0xecd09d).Draw("leave",385,128).Draw("autoOn",510,128)
    if WaveHud(hud) || WaveHud(playMenu) || WaveHud(lowHud)
        throw Error("Non-wave screen accepted")
    queue := [shiftedHud]
    AssertRun(RunRaid(0,2)=30,"")
    queue := [micHud]
    AssertRun(RunRaid(0,2)=30,"")
    queue := [farLeftHud]
    AssertRun(RunRaid(0,2)=30,"")
    queue := [lowHud]
    AssertRun(RunRaid(0,2)=30,"")
    queue := [tallHud]
    AssertRun(RunRaid(0,2)=30,"")
    confirm := Fixture().Draw("raidHud",424,21,0xffcc00).Pixel(375,113,0xc93b43)
    for boss in [1,2,3] {
        queue := [wave,playMenu]
        expected := "side:41,108 view:380,358 "
        if boss != 1 {
            queue.Push(Panel(1,1))
            expected .= "raid:" (boss=2 ? 254 : 370) ",106 "
        }
        queue.Push(Panel(boss,1),Panel(boss,2),Panel(boss,3),hud)
        AssertRun(RunRaid(0,boss)=30,expected "raid:858,223 raid:858,223 solo:225,442 ")
    }
    queue := [Panel(2,1),Panel(2,2),Panel(2,2)]
    AssertRun(RunRaid(0,2)=32,"raid:858,223 raid:858,223 ")
    queue := [Panel(1,3).Pixel(379,486,0)]
    AssertRun(RunRaid(0,1)=33,"")
    ; Short 800x477 window: PLAY SOLO (~88% height) and AUTO RAID: ON (~94% height) sit near the bottom.
    shortPanel := Fixture(800,477).Draw("raidTitle",330,35).Draw("solo",88,419).Draw("autoOn",347,448)
    shortPanel.Pixel(61,79,0xd63b5c).Pixel(302,468,0x4cb95c).Pixel(781,125,0x60587a).Draw("abyss",431,103)
    shortHud := Fixture(800,477).Draw("raidHud",340,18,0xf5d570).Draw("leave",300,96)
    queue := [shortPanel,shortHud]
    AssertRun(RunRaid(0,1)=30,"solo:148,424 ")
    queue := [confirm,wave]
    AssertRun(LeaveRaid(0,hud),"leave:426,120 leave:426,120 ")
    FileAppend("Raid navigation and guard checks passed", "*")
    ExitApp 0
} catch as err {
    FileAppend(err.Line " " err.Message, "*")
    ExitApp 1
}
