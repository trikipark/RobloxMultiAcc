RaidHud(f) => f.Find(["raidHud"],.436,.021,.616,.073) || f.Find(["raidHud"],.385,.021,.590,.073)
WaveHud(f) => f.WaveWord()
LeaveButton(f) => f.Find(["leave"],.390,.158,.525,.24) || f.Find(["leave"],.360,.158,.500,.24)
RaidView(f) => f.Find(["view"],.315,.53,.495,.67)
RaidTitle(f) => f.Find(["raidTitle"],.34,.045,.66,.19)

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
    solo := f.Find(["solo"],.115,.66,.35,.82)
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
    autoOn := f.Find(["autoOn"],.41,.78,.61,.88)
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
    p := LeaveButton(f)
    if !p
        return false
    Press(id,f,p)
    next := Capture(id)
    if next.x!=f.x || next.y!=f.y || next.w!=f.w || next.h!=f.h
        return false
    ; Confirmation replaces the text on the same button.
    if RaidHud(next) {
        if !RaidColor(next,{x:p.x-Round(p.w*.53),y:p.y-Round(p.h*.65)})
            return false
        Press(id,next,p)
    }
    loop 12 {
        Sleep 300
        next := Capture(id)
        if !RaidHud(next) && !LeaveButton(next) && WaveHud(next) && next.Side()
            return true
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
                loop 12 {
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
