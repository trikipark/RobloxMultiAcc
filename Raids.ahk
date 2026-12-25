RaidHud(f) => f.FindSpan(["raidHud"],.22,.010,.78,.110,.022)
WaveHud(f) => f.WaveWord()
LeaveButton(f) => f.FindSpan(["leave"],.22,.110,.74,.285,.016)
RaidView(f) => f.Find(["view"],.315,.53,.495,.67)
RaidTitle(f) => f.Find(["raidTitle"],.34,.045,.66,.19)

; The LEAVE button of the "RAID CLEARED!" popup, in either of its layouts.
RaidClearedLeave(f) {
    leave := ClearedLeaveRight(f)
    return leave ? leave : ClearedLeaveLeft(f)
}
; Blue LEAVE left of a red STOP AUTO, seen in the Pixelmas raid. Offsets are in banner widths.
ClearedLeaveLeft(f) {
    if !(b := TitleBand(f,true))
        return false
    y := b.y+b.w*.964
    for side in [-1,1]
        for dx in [-.195,.195]
            for dy in [-.035,.035]
                if !Near(f, b.x+(side*.2455+dx)*b.w, y+dy*b.w, side < 0 ? 0x438FD6 : 0xC93B43)
                    return false
    return {key:"raidClearedLeave",x:Round(b.x-.2455*b.w),y:Round(y),w:Round(b.w*.43),h:Round(b.w*.1)}
}
; Gold banner + red STOP AUTO + slate LEAVE right of it.
ClearedLeaveRight(f) {
    gx1 := Round(f.w*.32), gx2 := Round(f.w*.68)
    gy1 := Round(f.h*.12), gy2 := Round(f.h*.30)
    goldRows := 0
    y := gy1
    while y <= gy2 {
        rowGold := 0, rowTot := 0, x := gx1
        while x <= gx2 {
            c := NumGet(f.data,4*(y*f.w+x),"uint")
            r := (c>>16)&255, g := (c>>8)&255, b := c&255
            if r>200 && g>165 && b<95
                rowGold++
            rowTot++, x += 4
        }
        if rowTot && rowGold/rowTot >= 0.45
            goldRows++
        y += 2
    }
    if goldRows < 4
        return false
    rx1 := Round(f.w*.22), rx2 := Round(f.w*.49)
    ry1 := Round(f.h*.65), ry2 := Round(f.h*.90)
    rMinX := f.w, rMaxX := -1, rMinY := f.h, rMaxY := -1, rCnt := 0
    y := ry1
    while y <= ry2 {
        x := rx1
        while x <= rx2 {
            c := NumGet(f.data,4*(y*f.w+x),"uint")
            r := (c>>16)&255, g := (c>>8)&255, b := c&255
            if r>165 && g<95 && b<110 && r>g*1.8 {
                rCnt++
                if x < rMinX
                    rMinX := x
                if x > rMaxX
                    rMaxX := x
                if y < rMinY
                    rMinY := y
                if y > rMaxY
                    rMaxY := y
            }
            x += 2
        }
        y += 2
    }
    bw := rMaxX - rMinX, bh := rMaxY - rMinY
    if rCnt < 120 || bw < Round(f.w*.10) || bh < Round(f.h*.03)
        return false
    if rCnt / Max(1, (bw/2 + 1)*(bh/2 + 1)) < 0.35
        return false
    lx1 := Max(0, f.w - rMaxX), lx2 := Min(f.w - 1, f.w - rMinX)
    lCnt := 0, lTot := 0, y := rMinY
    while y <= rMaxY {
        x := lx1
        while x <= lx2 {
            c := NumGet(f.data,4*(y*f.w+x),"uint")
            r := (c>>16)&255, g := (c>>8)&255, b := c&255
            if r>=70 && r<=145 && g>=65 && g<=140 && b>=80 && b<=155 && Abs(r-g)<25
                lCnt++
            lTot++, x += 2
        }
        y += 2
    }
    if !lTot || lCnt/lTot < 0.35
        return false
    return {key:"raidClearedLeave",x:Round((lx1+lx2)/2),y:Round((rMinY+rMaxY)/2),w:lx2-lx1,h:bh}
}

; Use the title as the origin and its width as the scale of the Raid Boss panel.
RaidPoint(t,dx,dy) => {key:"raid",x:t.x+Round(dx*t.w/145),y:t.y+Round(dy*t.w/145)}
RaidColor(f,p,red := true) {
    if p.x<0 || p.y<0 || p.x>=f.w || p.y>=f.h
        return false
    c := NumGet(f.data,4*(p.y*f.w+p.x),"uint")
    r := (c>>16)&255, g := (c>>8)&255, b := c&255
    return red ? (r>150 && g<115 && b<140 && r>g*1.6) : (g>130 && r<135 && b<150)
}
RaidPanel(f) {
    t := RaidTitle(f)
    if !t
        return false
    solo := f.Find(["solo"],.06,.64,.37,.94)
    if !solo || Abs(solo.x-t.x+254*t.w/145)>15 || Abs(solo.y-t.y-383*t.w/145)>15
        return false
    selected := 0
    loop 3 {
        if RaidColor(f,RaidPoint(t,-341+(A_Index-1)*116,37))
            selected := A_Index
    }
    abyss := f.Find(["abyss"],.526,.17,.655,.29)
    ; The enabled arrow changes from red on Normal to purple on Nightmare.
    arrow := RaidPoint(t,379,83)
    if arrow.x >= f.w || arrow.y >= f.h
        return false
    color := NumGet(f.data,4*(arrow.y*f.w+arrow.x),"uint")
    r := (color>>16)&255, g := (color>>8)&255, b := color&255
    purple := b>165 && b>r+35 && r>g+35 && g<145
    right := RaidColor(f,arrow) || purple
    autoOn := f.Find(["autoOn"],.35,.75,.65,.98)
    return {title:t,solo:solo,selected:selected,abyss:abyss && !right,right:right,
        autoOn:autoOn && RaidColor(f,RaidPoint(t,-100,426),false)}
}
RaidState(f) {
    if panel := RaidPanel(f)
        return {key:"panel" panel.selected "-abyss" panel.abyss "-auto" panel.autoOn "-right" panel.right,x:panel.title.x,y:panel.title.y}
    if RaidHud(f)
        return LeaveButton(f)
    if v := RaidView(f)
        return v
    return WaveHud(f)
}

LeaveRaid(id,f) {
    cur := f
    loop 3 {
        if c := RaidClearedLeave(cur) {
            Press(id,cur,c)
        } else if p := LeaveButton(cur) {
            Press(id,cur,p)
            next := Capture(id)
            if next.x!=cur.x || next.y!=cur.y || next.w!=cur.w || next.h!=cur.h
                return false
            if c := RaidClearedLeave(next) {
                Press(id,next,c)
            } else if RaidHud(next) {
                ; Confirmation replaces the text on the same button.
                if !RaidColor(next,{x:p.x-Round(p.w*.53),y:p.y-Round(p.h*.65)})
                    goto WaitNext
                Press(id,next,p)
            }
        } else if !RaidHud(cur) && !LeaveButton(cur) && !RaidClearedLeave(cur) && WaveHud(cur) && cur.Side() {
            return true
        }
        WaitNext:
        loop 12 {
            Sleep 300
            next := Capture(id)
            if !RaidHud(next) && !LeaveButton(next) && !RaidClearedLeave(next) && WaveHud(next) && next.Side()
                return true
            if c := RaidClearedLeave(next) {
                Press(id,next,c)
            }
        }
        cur := Capture(id)
    }
    return false
}

RunRaid(id,choice) {
    arrows := 0, tabClicked := false, toggled := false, opened := false, viewed := false
    loop 16 {
        f := Capture(id)
        if RaidHud(f)
            return LeaveButton(f) ? 30 : 31
        if panel := RaidPanel(f) {
            t := panel.title
            if panel.selected != choice {
                if tabClicked || !panel.selected
                    return 32
                Press(id,f,RaidPoint(t,-341+(choice-1)*116,46))
                tabClicked := true
            } else if !panel.abyss {
                if !panel.right || arrows >= 2
                    return 32
                Press(id,f,RaidPoint(t,379,163))
                arrows++
            } else if !panel.autoOn {
                if toggled || !RaidColor(f,RaidPoint(t,-100,426))
                    return 33
                Press(id,f,RaidPoint(t,0,429))
                toggled := true
            } else {
                Press(id,f,panel.solo)
                loop 16 {
                    if RaidHud(Capture(id))
                        return 30
                    Sleep 350
                }
                return 34
            }
        } else if !viewed && f.Menu() && (v := RaidView(f)) {
            Press(id,f,v)
            viewed := true
        } else if !opened && !viewed && !tabClicked && !arrows {
            if !WaveHud(f) || !(p := f.Side())
                return 31
            Press(id,f,p)
            opened := true
        }
        Sleep 250
    }
    return 32
}
