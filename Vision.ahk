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
                    hit := gold ? (r>185 && g>145 && b<180 && (r-b)>35) : red ? (r>235 && g<105 && b<125) : (r>180 && g>180 && b>180)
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
    WaveWord() => this.FindSpan(["wave"], .22, .010, .78, .110, .012)
    ; Isolate 2D text islands inside a region after stripping gold box borders,
    ; so neighboring borders, icons, or rows above/below never merge with the label.
    FindSpan(keys, left, top, right, bottom, gapFrac) {
        x0 := Floor(this.w*left), x1 := Floor(this.w*right)
        y0 := Floor(this.h*top), y1 := Floor(this.h*bottom)
        gw := x1 - x0, gh := y1 - y0
        if gw < 4 || gh < 4
            return false
        gap := Max(4, Round(this.w*gapFrac))
        maxHBorder := Max(24, Round(this.w*0.14))
        maxVCnt := Floor(gh*0.45)
        gold := keys[1] = "raidHud" || keys[1] = "wave", red := keys[1] = "close"
        g := Buffer(gw*gh, 0)
        loop gh {
            ry := A_Index - 1, y := y0 + ry
            ptr := this.data + (y*this.w + x0)*4
            rowOff := ry*gw
            loop gw {
                c := NumGet(ptr, "uint"), ptr += 4
                r := (c>>16)&255, gr := (c>>8)&255, b := c&255
                if gold ? (r>185 && gr>145 && b<180 && (r-b)>35) : red ? (r>235 && gr<105 && b<125) : (r>180 && gr>180 && b>180)
                    NumPut("uchar", 1, g, rowOff + A_Index - 1)
            }
            if gold {
                segStart := -1, lastHit := -1
                loop gw + 1 {
                    rx := A_Index - 1
                    isHit := rx < gw && NumGet(g, rowOff + rx, "uchar")
                    if isHit {
                        if segStart < 0
                            segStart := rx
                        lastHit := rx
                    } else if segStart >= 0 && (rx = gw || rx - lastHit > 4) {
                        if lastHit - segStart + 1 > maxHBorder {
                            k := segStart
                            while k <= lastHit
                                NumPut("uchar", 0, g, rowOff + k++)
                        }
                        segStart := -1, lastHit := -1
                    }
                }
            }
        }
        if gold {
            loop gw {
                rx := A_Index - 1, vc := 0
                loop gh
                    vc += NumGet(g, (A_Index-1)*gw + rx, "uchar")
                if vc > maxVCnt {
                    loop gh
                        NumPut("uchar", 0, g, (A_Index-1)*gw + rx)
                }
            }
        }
        parent := [], boxes := [], prevSegs := []
        FindRoot(id) {
            while parent[id] != id {
                parent[id] := parent[parent[id]]
                id := parent[id]
            }
            return id
        }
        UnionId(a, b) {
            ra := FindRoot(a), rb := FindRoot(b)
            if ra = rb
                return ra
            parent[rb] := ra
            ba := boxes[ra], bb := boxes[rb]
            if bb.x0 < ba.x0
                ba.x0 := bb.x0
            if bb.x1 > ba.x1
                ba.x1 := bb.x1
            if bb.y0 < ba.y0
                ba.y0 := bb.y0
            if bb.y1 > ba.y1
                ba.y1 := bb.y1
            return ra
        }
        loop gh {
            ry := A_Index - 1, rowOff := ry*gw, curSegs := []
            s0 := -1, last := -1
            loop gw + 1 {
                rx := A_Index - 1
                hit := rx < gw && NumGet(g, rowOff + rx, "uchar")
                if hit {
                    if s0 < 0
                        s0 := rx
                    last := rx
                } else if s0 >= 0 && (rx = gw || rx - last > gap) {
                    id := parent.Length + 1
                    parent.Push(id)
                    boxes.Push({x0:s0, x1:last, y0:ry, y1:ry})
                    for ps in prevSegs
                        if s0 <= ps.x1 + gap && last >= ps.x0 - gap
                            id := UnionId(id, ps.id)
                    curSegs.Push({x0:s0, x1:last, id:id})
                    s0 := -1, last := -1
                }
            }
            prevSegs := curSegs
        }
        for i, p in parent {
            if p != i
                continue
            bx := boxes[i]
            bh := bx.y1 - bx.y0 + 1
            if bh < 4 || bh > 60
                continue
            rows := []
            ry := bx.y0
            while ry <= bx.y1 {
                line := "", rowOff := ry*gw, rx := bx.x0
                while rx <= bx.x1
                    line .= NumGet(g, rowOff + rx++, "uchar") ? "1" : "0"
                rows.Push(line)
                ry++
            }
            if found := MatchLine(rows, keys, x0 + bx.x0, y0 + bx.y0)
                return found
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
                        return {key:"swords",x:mid,y:y-Round(run*.23),h:Round(run/6),w:run}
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

; The red X of an open panel.
PlayCloseButton(f) {
    if c := f.Find(["close"], .81, .03, .995, .22)
        return c
    rx1 := Round(f.w*.84), rx2 := Round(f.w*.985)
    ry1 := Round(f.h*.04), ry2 := Round(f.h*.24)
    minX := f.w, maxX := -1, minY := f.h, maxY := -1, cnt := 0
    y := ry1
    while y <= ry2 {
        x := rx1
        while x <= rx2 {
            c := NumGet(f.data, 4*(y*f.w+x), "uint")
            r := (c>>16)&255, g := (c>>8)&255, b := c&255
            if r>160 && g<90 && b<95 && r>g*1.8 {
                cnt++
                if x < minX
                    minX := x
                if x > maxX
                    maxX := x
                if y < minY
                    minY := y
                if y > maxY
                    maxY := y
            }
            x += 2
        }
        y += 2
    }
    bw := maxX - minX, bh := maxY - minY
    if cnt < 45 || bw < 14 || bw > 70 || bh < 14 || bh > 60
        return false
    if cnt / Max(1, (bw/2 + 1)*(bh/2 + 1)) < 0.40
        return false
    return {key:"playClose", x:Round((minX+maxX)/2), y:Round((minY+maxY)/2), w:bw, h:bh}
}

; Is the pixel within tol of an RGB color? Flat interface colors stay exact at every window size.
Near(f, x, y, rgb, tol := 40) {
    x := Round(x), y := Round(y)
    if x<0 || y<0 || x>=f.w || y>=f.h
        return false
    c := NumGet(f.data, 4*(y*f.w+x), "uint")
    return Abs(((c>>16)&255)-((rgb>>16)&255)) <= tol && Abs(((c>>8)&255)-((rgb>>8)&255)) <= tol && Abs((c&255)-(rgb&255)) <= tol
}

; A panel's solid title banner, red or gold, centered at any height: its center x, top y and width.
TitleBand(f, gold := false) {
    Hit(x, y) {
        c := NumGet(f.data, 4*(y*f.w+x), "uint")
        r := (c>>16)&255, g := (c>>8)&255, b := c&255
        return gold ? (r>190 && g>150 && b<110) : (r>150 && g<80 && b<100)
    }
    left := Floor(f.w*.37), right := Floor(f.w*.63), y := 0, rows := 0
    loop Floor(f.h*.7) {
        rows := Hit(left,y) && Hit(right,y) ? rows+1 : 0
        if rows = 12 {
            ; Measure just under the top edge, above the title's lettering.
            top := y-11, row := top+3
            while left > 0 && Hit(left-1,row)
                left--
            while right < f.w-1 && Hit(right+1,row)
                right++
            return {x:(left+right)/2, y:top, w:right-left+1}
        }
        y++
    }
    return false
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
