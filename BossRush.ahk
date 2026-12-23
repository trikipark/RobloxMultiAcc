#Requires AutoHotkey v2.0
#SingleInstance Off
#NoTrayIcon
#Include BossLabels.ahk
#Include RaidLabels.ahk
#Include Raids.ahk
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
    if RaidHud(f) || LeaveButton(f) {
        if !RaidHud(f) || !LeaveRaid(id,f)
            return 35
    }
    ; Retry navigation only when the very same label is still visible.
    step := 0, retryAt := 0, retried := false
    loop 15 {
        f := Capture(id)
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
        for p in [RaidState(f),RaidHud(f),LeaveButton(f),f.Find(["autoOn"],.35,.75,.65,.98), f.Side(), f.Swords(), f.Menu(), f.Boss(), f.Action(), f.Find(["close"],.81,.03,.995,.22)]
            if p
                FileAppend(p.key " " p.x "," p.y " ", "*")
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
            if !RegExMatch(A_Args[A_Args.Length],"^raid([123])$",&m)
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
