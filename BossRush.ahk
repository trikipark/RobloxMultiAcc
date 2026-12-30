#Requires AutoHotkey v2.0
#SingleInstance Off
#NoTrayIcon
#Include BossLabels.ahk
#Include RaidLabels.ahk
#Include Raids.ahk
#Include FoodLabels.ahk
#Include Food.ahk
#Include Pixelmas.ahk
#Include ElementalRush.ahk
CoordMode "Mouse", "Screen"
stopEvent := 0
DllCall("SetThreadDpiAwarenessContext", "ptr", -4, "ptr")

#Include Vision.ahk

Capture(id) {
    CheckStop()
    if !WinActive(id)
        ExitApp 13
    WinGetClientPos &x, &y, &w, &h, id
    return Frame(x,y,w,h)
}

CheckStop() {
    if stopEvent && DllCall("WaitForSingleObject", "ptr", stopEvent, "uint", 0) != 258
        ExitApp 20
}

Glide(id, x, y) {
    MouseGetPos &sx, &sy
    distance := Sqrt((sx-x)**2 + (sy-y)**2)
    steps := Min(38, 14 + Round(distance/55))
    SendMode "Event"
    SetMouseDelay -1
    loop steps {
        CheckStop()
        if !WinActive(id)
            ExitApp 13
        if GetKeyState("LButton","P")
            ExitApp 17
        t := A_Index / steps
        t := t*t*(3-2*t)
        MouseMove Round(sx+(x-sx)*t), Round(sy+(y-sy)*t), 0
        Sleep 15
    }
}

; Only a verified non-client title bar is safe for the extra focus click.
IsCaption(hwnd,x,y) {
    coords := (x & 0xffff) | ((y & 0xffff)<<16)
    return DllCall("SendMessageTimeoutW","ptr",hwnd,"uint",0x84,"uptr",0,"ptr",coords,
        "uint",2,"uint",150,"uptr*",&hit := 0,"ptr") && hit = 2
}

FocusCaption(id) {
    WinGetClientPos &x,&y,&w,&h,id
    WinGetPos &wx,&wy,,,id
    tx := x + w//2, ty := (wy+y)//2
    hwnd := WinActive(id)
    if !hwnd
        ExitApp 13
    if !IsCaption(hwnd,tx,ty)
        return
    Glide(id,tx,ty)
    Sleep 180
    MouseGetPos &mx,&my,&under
    if under != hwnd || !WinActive(id) || !IsCaption(hwnd,mx,my)
        ExitApp 16
    if Abs(mx-tx)>2 || Abs(my-ty)>2 || GetKeyState("LButton","P")
        ExitApp 17
    LeftPress()
    Sleep 450
}

Press(id, f, point) {
    CheckStop()
    x := f.x+point.x, y := f.y+point.y
    ; The PLAY label sits below the center of the swords icon.
    if point.key = "side"
        y -= Round(point.h*2.1)
    if point.key = "side" || point.key = "swords" {
        ; Enter the icon off-center, then move within it after focus changes.
        Glide(id,x+point.h,y+3)
        Sleep 130
        Glide(id,x,y)
    } else {
        Glide(id,x,y)
    }
    Sleep 300
    WinGetClientPos &cx, &cy, &cw, &ch, id
    MouseGetPos &mx, &my, &under
    if !WinActive(id) || cx != f.x || cy != f.y || cw != f.w || ch != f.h
        ExitApp 13
    if under != WinActive(id)
        ExitApp 16
    if Abs(mx-x)>2 || Abs(my-y)>2 || GetKeyState("LButton", "P")
        ExitApp 17
    LeftPress()
    Sleep 700
}

LeftPress() {
    SendMode "Event"
    SetMouseDelay 10
    CheckStop()
    Click "Left Down"
    try {
        Sleep 145
    } finally {
        Click "Left Up"
    }
}

RunRush(id, focusFirst := false, raid := 0) {
    if !WinActive(id) || WinGetProcessName(id) != "RobloxPlayerBeta.exe"
        return 13
    if focusFirst
        FocusCaption(id)
    if raid
        return RunRaid(id,raid)
    f := Capture(id)
    ; A failed raid setup may have left the selection panel open.
    if RaidTitle(f) {
        closeMark := f.Find(["close"],.81,.03,.995,.22)
        if !closeMark
            return 35
        Press(id,f,closeMark)
        f := Capture(id)
    }
    if v := PixelView(f) {
        Press(id,f,v.close)
        f := Capture(id)
    }
    if RaidHud(f) || LeaveButton(f) || RaidClearedLeave(f) {
        if !LeaveRaid(id,f)
            return 35
    }
    ; Retry navigation only when the very same label is still visible.
    step := 0, retryAt := 0, retried := false, recoveredRaid := false
    loop 20 {
        f := Capture(id)
        if RaidClearedLeave(f) {
            if !LeaveRaid(id,f)
                return 35
            step := 0, retryAt := 0, retried := false
            continue
        }
        if f.Boss() {
            step := 2, retryAt := 0
            a := f.Action()
            if a && a.key = "rest" {
                closeMark := f.Find(["close"], .81,.03,.995,.22)
                if closeMark
                    Press(id,f,closeMark)
                return 10
            }
            if a && a.key = "ready" {
                Press(id,f,a)
                loop 6 {
                    Sleep 350
                    if !Capture(id).Boss()
                        return 0
                }
                ; START RUSH did not close the panel — close it so a hidden Raid underneath can be left cleanly.
                f := Capture(id)
                closeMark := f.Find(["close"], .81,.03,.995,.22)
                if closeMark
                    Press(id,f,closeMark)
                if !recoveredRaid {
                    f := Capture(id)
                    if !(RaidHud(f) || LeaveButton(f) || RaidClearedLeave(f)) {
                        Sleep 450
                        f := Capture(id)
                    }
                    if RaidHud(f) || LeaveButton(f) || RaidClearedLeave(f) {
                        if !LeaveRaid(id,f)
                            return 35
                        recoveredRaid := true, step := 0, retryAt := 0, retried := false
                        continue
                    }
                }
                return 12
            }
        } else if step < 2 && (p := f.Menu()) {
            Press(id,f,p)
            step := 2, retryAt := A_TickCount+1200, retried := false
        } else if !step && (p := f.Side()) {
            Press(id,f,p)
            step := 1, retryAt := A_TickCount+1200
        } else if step && retryAt && A_TickCount >= retryAt && !retried {
            p := step = 1 ? f.Side() : f.Menu()
            if p {
                Press(id,f,p)
                retried := true
            }
        }
        Sleep 250
    }
    if step = 1
        return Capture(id).Side() ? 18 : 21
    return step = 2 ? (retryAt ? 19 : 22) : 11
}

RunFeed(id, food, hours, focusFirst := false) {
    if !WinActive(id) || WinGetProcessName(id) != "RobloxPlayerBeta.exe"
        return 13
    if focusFirst
        FocusCaption(id)
    return EatFood(id,food,hours)
}

RunPixelmas(id, focusFirst := false) {
    if !WinActive(id) || WinGetProcessName(id) != "RobloxPlayerBeta.exe"
        return 13
    if focusFirst
        FocusCaption(id)
    return EnterPixelmas(id)
}

RunAfk(id, focusFirst := false) {
    if !WinActive(id) || WinGetProcessName(id) != "RobloxPlayerBeta.exe"
        return 13
    if focusFirst
        FocusCaption(id)
    f := Capture(id)
    ; If a modal with a top-right X (such as PLAY) is already open, close it.
    if c := PlayCloseButton(f) {
        Press(id, f, c)
        return 40
    }
    p := f.Side()
    if !p
        return 41
    Press(id, f, p)
    closed := false
    loop 8 {
        Sleep 250
        next := Capture(id)
        if c := PlayCloseButton(next) {
            Press(id, next, c)
            closed := true
            break
        }
    }
    if !closed
        return 41
    loop 6 {
        Sleep 200
        if !PlayCloseButton(Capture(id))
            return 40
    }
    return 40
}

try {
    if A_Args.Length >= 2 && A_Args[1] = "--inspect" {
        pic := LoadPicture(A_Args[2])
        bm := Buffer(32)
        DllCall("GetObject", "ptr", pic, "int", bm.Size, "ptr", bm)
        offset := A_Args.Length > 2 ? Integer(A_Args[3]) : 0
        if A_Args.Length = 6
            f := Frame(Integer(A_Args[4]),offset,Integer(A_Args[5]),Integer(A_Args[6]),pic)
        else
            f := Frame(0,offset,NumGet(bm,4,"int"),NumGet(bm,8,"int")-offset,pic)
        DllCall("DeleteObject","ptr",pic)
        for p in [RaidState(f),RaidHud(f),LeaveButton(f),RaidClearedLeave(f),PlayCloseButton(f),f.Find(["autoOn"],.35,.75,.65,.98), f.Side(), f.Swords(), f.Menu(), f.Boss(), f.Action()]
            if p
                FileAppend(p.key " " p.x "," p.y " ", "*")
        if p := PixelButton(f)
            FileAppend("pixelmasButton " p.x "," p.y " ", "*")
        if level := RaidLevel(f)
            FileAppend("raidLevel " level " ", "*")
        if v := PixelView(f)
            FileAppend("pixelmas raid" v.raid " level" v.level " ready" v.ready " tab " v.tab.x "," v.tab.y " next " v.next.x "," v.next.y " solo " v.solo.x "," v.solo.y " close " v.close.x "," v.close.y " ", "*")
        if b := FoodButton(f)
            FileAppend("bagButton " b.x "," b.y " ", "*")
        if em := ElementalModal(f)
            FileAppend("elemental " em.kind " noKeys" (em.noKeys ? 1 : 0) " retry " em.retry.x "," em.retry.y " ", "*")
        if p := FoodPopup(f)
            FileAppend("replacePopup close " p.close.x "," p.close.y (p.replace ? " replace " p.replace.x "," p.replace.y : "") " ", "*")
        if v := FoodView(f) {
            FileAppend("bag " v.x "," v.y " ", "*")
            if page := FoodPage(f,v) {
                FileAppend("food ", "*")
                for state in page
                    FileAppend((state = "" ? "?" : SubStr(state,1,1)), "*")
                now := FoodRunning(f,v)
                FileAppend(" running " now.slot " left " now.left " ", "*")
            }
        }
        ExitApp 0
    }
    ; A manager already running during an update still passes just the HWND.
    if A_Args.Length = 1 && IsInteger(A_Args[1])
        ExitApp RunRush("ahk_id " A_Args[1])
    if (A_Args.Length >= 2 && A_Args.Length <= 4) && IsInteger(A_Args[1]) {
        stopEvent := DllCall("OpenEventW", "uint", 0x100000, "int", 0, "str", A_Args[2], "ptr")
        if !stopEvent
            ExitApp 14
        CheckStop()
        focus := A_Args.Length >= 3 && A_Args[3] = "focus"
        raid := 0
        if A_Args.Length > (focus ? 3 : 2) {
            extra := A_Args[A_Args.Length]
            if extra = "afk"
                ExitApp RunAfk("ahk_id " A_Args[1], focus)
            if extra = "pixelmas"
                ExitApp RunPixelmas("ahk_id " A_Args[1], focus)
            if extra = "elemental"
                ExitApp RunElementalRush("ahk_id " A_Args[1], focus)
            if RegExMatch(extra,"^feed([1-9]|10)x([1-5])$",&m)
                ExitApp RunFeed("ahk_id " A_Args[1], Integer(m[1]), Integer(m[2]), focus)
            if !RegExMatch(extra,"^raid([123])$",&m)
                ExitApp 14
            raid := Integer(m[1])
        }
        ExitApp RunRush("ahk_id " A_Args[1], focus, raid)
    }
    ExitApp 14
} catch as err {
    FileAppend(err.Line " " err.Message, "**")
    ExitApp 14
}
