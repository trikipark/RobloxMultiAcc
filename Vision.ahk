; Read the same 32-bit pixels for live windows and offline screenshot tests.
class Frame {
    __New(x, y, w, h, picture := 0) {
        this.x := x, this.y := y, this.w := w, this.h := h
        info := Buffer(40, 0)
        NumPut("uint", 40, "int", w, "int", -h, "ushort", 1, "ushort", 32, info)
        screen := DllCall("GetDC", "ptr", 0, "ptr")
        dest := DllCall("CreateCompatibleDC", "ptr", screen, "ptr")
        src := picture ? DllCall("CreateCompatibleDC", "ptr", screen, "ptr") : screen
        if picture
            DllCall("SelectObject", "ptr", src, "ptr", picture, "ptr")
        this.bmp := DllCall("CreateDIBSection", "ptr", screen, "ptr", info, "uint", 0, "ptr*", &data := 0, "ptr", 0, "uint", 0, "ptr")
        this.data := data
        DllCall("SelectObject", "ptr", dest, "ptr", this.bmp, "ptr")
        ok := DllCall("BitBlt", "ptr", dest, "int", 0, "int", 0, "int", w, "int", h, "ptr", src, "int", x, "int", y, "uint", 0x00CC0020)
        DllCall("GdiFlush")
        DllCall("DeleteDC", "ptr", dest)
        if picture
            DllCall("DeleteDC", "ptr", src)
        DllCall("ReleaseDC", "ptr", 0, "ptr", screen)
        if !ok || !data
            throw Error("Capture failed")
    }
    __Delete() {
        if this.HasOwnProp("bmp")
            DllCall("DeleteObject", "ptr", this.bmp)
    }
    ; Split a region into lines of white lettering, or red marks for the X.
    Find(keys, left, top, right, bottom) {
        x := Floor(this.w*left), y := Floor(this.h*top)
        width := Floor(this.w*right)-x, height := Floor(this.h*bottom)-y
        red := keys[1] = "close", gold := keys[1] = "raidHud", rows := []
        loop height+1 {
            line := ""
            if A_Index <= height {
                ptr := this.data + (y*this.w+x)*4
                loop width {
                    c := NumGet(ptr, "uint"), ptr += 4
                    r := (c>>16)&255, g := (c>>8)&255, b := c&255
                    hit := gold ? (r>210 && g>155 && b<135) : red ? (r>235 && g<105 && b<125) : (r>180 && g>180 && b>180)
                    line .= hit ? "1" : "0"
                }
            }
            if InStr(line,"1")
                rows.Push(line)
            else if rows.Length {
                if rows.Length >= 4 && rows.Length <= 60 {
                    result := MatchLine(rows, keys, x, y-rows.Length)
                    if result
                        return result
                }
                rows := []
            }
            y++
        }
        return false
    }
    ; Group gold columns into words before measuring height. The counter can
    ; shift the centered heading or have taller digits when a run resets.
    WaveWord() {
        left := Floor(this.w*.34), right := Floor(this.w*.66)
        top := Floor(this.h*.029), bottom := Floor(this.h*.069)
        gap := Max(4,Round(this.h*.012))
        rows := [], last := -1, origin := left
        loop right-left+gap {
            x := left+A_Index-1, ink := false
            loop bottom-top {
                y := top+A_Index-1
                hit := false
                if x < right {
                    c := NumGet(this.data,4*(y*this.w+x),"uint")
                    hit := ((c>>16)&255)>210 && ((c>>8)&255)>155 && (c&255)<100
                }
                if rows.Length < A_Index
                    rows.Push("")
                rows[A_Index] .= hit ? "1" : "0"
                if hit
                    ink := true
            }
            if ink
                last := x
            if last < 0 || x-last < gap
                continue
            firstY := top
            while rows.Length && !InStr(rows[1],"1") {
                rows.RemoveAt(1)
                firstY++
            }
            while rows.Length && !InStr(rows[rows.Length],"1")
                rows.Pop()
            if rows.Length >= 4 && (word := MatchLine(rows,["wave"],origin,firstY))
                return word
            rows := [], last := -1, origin := x+1
        }
        return false
    }
    ; Split a horizontal strip into separate ink spans by blank column gaps so
    ; neighboring borders or buttons never merge with the target label.
    FindSpan(keys, left, top, right, bottom, gapFrac) {
        x0 := Floor(this.w*left), x1 := Floor(this.w*right)
        y0 := Floor(this.h*top), y1 := Floor(this.h*bottom)
        gap := Max(4, Round(this.w*gapFrac))
        gold := keys[1] = "raidHud", red := keys[1] = "close"
        rows := [], last := -1, origin := x0
        loop x1-x0+gap {
            x := x0+A_Index-1, ink := false
            loop y1-y0 {
                y := y0+A_Index-1, hit := false
                if x < x1 {
                    c := NumGet(this.data,4*(y*this.w+x),"uint")
                    r := (c>>16)&255, g := (c>>8)&255, b := c&255
                    hit := gold ? (r>210 && g>155 && b<135) : red ? (r>235 && g<105 && b<125) : (r>180 && g>180 && b>180)
                }
                if rows.Length < A_Index
                    rows.Push("")
                rows[A_Index] .= hit ? "1" : "0"
                if hit
                    ink := true
            }
            if ink
                last := x
            if last < 0 || x-last < gap
                continue
            firstY := y0
            while rows.Length && !InStr(rows[1],"1") {
                rows.RemoveAt(1)
                firstY++
            }
            while rows.Length && !InStr(rows[rows.Length],"1")
                rows.Pop()
            if rows.Length >= 4 && rows.Length <= 60 && (found := MatchLine(rows,keys,origin,firstY))
                return found
            rows := [], last := -1, origin := x+1
        }
        return false
    }
    Boss() => this.Find(["boss"], .34, .025, .66, .24)
    Side() {
        label := this.Find(["side"], 0, .06, .095, .36)
        return label ? label : this.Swords()
    }
    ; Locate the red strip between the swords and PLAY independently of text.
    Swords() {
        width := Min(170, Floor(this.w*.16))
        y := Floor(this.h*.085)
        loop Floor(this.h*.32) {
            run := 0
            loop width {
                x := A_Index-1
                c := NumGet(this.data,(y*this.w+x)*4,"uint")
                if Abs(((c>>16)&255)-214)<16 && Abs(((c>>8)&255)-81)<16 && Abs((c&255)-67)<16 {
                    run++
                    continue
                }
                if run >= 26 && run <= 110 && y >= run && x-run < run*.75 {
                    mid := x-run//2
                    if this.BladePair(mid,y,run)
                        return {key:"swords",x:mid,y:y-Round(run*.23),h:Round(run/6)}
                }
                run := 0
            }
            y++
        }
        return false
    }
    BladePair(mid,y,w) {
        for sign in [-1,1] {
            silver := 0, gold := 0
            loop 10 {
                row := y-Round(w*(.08+A_Index*.056))
                loop 8 {
                    col := mid+sign*Round(w*A_Index*.045)
                    c := NumGet(this.data,(row*this.w+col)*4,"uint")
                    r := (c>>16)&255, g := (c>>8)&255, b := c&255
                    if row < y-w*.32 && b>180 && g>130 && r>140
                        silver++
                    if row >= y-w*.32 && r>180 && g>100 && b<75
                        gold++
                }
            }
            if silver<4 || gold<2
                return false
        }
        return true
    }
    Menu() => this.Find(["start"], .501, .51, .704, .715)
    Action() {
        a := this.Find(["rest","ready"], .665, .603, .934, .84)
        if !a || a.key = "rest"
            return a
        b := this.Find(["rush"], .665, .63, .934, .90)
        if !b || Abs(a.x-b.x)>a.h || b.y-a.y<a.h || b.y-a.y>3*a.h
            return false
        a.y := (a.y+b.y)//2
        c := NumGet(this.data, (this.w*a.y+a.x)*4, "uint")
        return Abs(((c>>16)&255)-214)<40 && Abs(((c>>8)&255)-126)<40 && (c&255)<80 ? a : false
    }
}

MatchLine(rows, keys, x, y) {
    l := StrLen(rows[1]), r := 0, h := rows.Length
    for row in rows {
        l := Min(l, InStr(row,"1"))
        r := Max(r, InStr(row,"1",, -1))
    }
    w := r-l+1
    for key in keys {
        sample := Labels[key], sw := StrLen(sample[1]), sh := sample.Length
        if Abs(w*sh/(h*sw)-1) > .20
            continue
        errors := 0
        loop sh {
            ref := sample[A_Index], row := rows[1+Floor((A_Index-.5)*h/sh)]
            loop sw
                errors += SubStr(row,l+Floor((A_Index-.5)*w/sw),1) != SubStr(ref,A_Index,1)
        }
        if errors <= sw*sh*.17
            return {key:key, x:x+l-1+w//2, y:y+h//2, h:h, w:w}
    }
    return false
}
