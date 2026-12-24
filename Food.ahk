; Auto Feed: BAG > KITCHEN > FOOD BAG, then eat the account's food up to its hours.
; The right food is topped up, a different one is replaced.
; Offsets are from the BAG title, measured on a 917 x 617 window where the red X
; sits 385 px to the right of it. Everything scales with that distance.
; Exit codes: 40 no food, 46 Food Bag not reached, 47 button unreadable, 48 timer
; unreadable, 49 EAT not confirmed. Otherwise 1000 + 1000 per food eaten + 500 if
; another food was replaced + the minutes now left.

; The game centers its panels, so a tall window (two accounts side by side) has the
; Bag halfway down and a wide one has it near the top. Find the title by its gold
; banner, wherever that is.
FoodTitle(f,key,gapFrac) {
    x1 := Floor(f.w*.33), x2 := Floor(f.w*.67), top := -1
    loop Floor(f.h*.7) {
        y := A_Index-1
        if FoodGold(f,x1,y) && FoodGold(f,x2,y) {
            if top < 0
                top := y
        } else if top >= 0 {
            if y-top >= 14 && (t := f.FindSpan([key],.25,top/f.h,.75,y/f.h,gapFrac))
                return t
            top := -1
        }
    }
    return f.FindSpan([key],.25,.02,.75,.23,gapFrac)
}
FoodGold(f,x,y) {
    c := NumGet(f.data,4*(y*f.w+x),"uint")
    r := (c>>16)&255, g := (c>>8)&255, b := c&255
    return r>140 && g>r*.7 && g<r && b<r*.55
}
; A panel's red X inside a box: a few full-width red rows sit above the cross.
FoodClose(f,left,top,right,bottom) {
    x0 := Max(0,Round(left)), x1 := Min(f.w,Round(right)), y := Max(0,Round(top)), end := Min(f.h,Round(bottom))
    from := -1, rows := 0
    while y < end {
        run := 0, best := 0, at := 0, x := x0
        while x <= x1 {
            red := false
            if x < x1 {
                c := NumGet(f.data,4*(y*f.w+x),"uint")
                r := (c>>16)&255, g := (c>>8)&255, b := c&255
                red := r>160 && g<100 && b<110 && r>g*1.8
            }
            if red
                run++
            else {
                if run > best
                    best := run, at := x-run
                run := 0
            }
            x++
        }
        if best >= f.w*.02 && best <= f.w*.06 {
            rows := rows && Abs(at-from) <= 2 ? rows+1 : 1, from := at
            if rows = 4
                return {key:"food", x:at+best//2, y:y-3+Round(best*.42), w:best}
        } else {
            rows := 0
        }
        y++
    }
    return false
}

FoodView(f) {
    if !(t := FoodTitle(f,"bagTitle",.015))
        return false
    ; Lettering grows less than the panel on big windows, so only the X gives the scale.
    s := t.w/47
    if !(c := FoodClose(f,t.x+300*s,t.y-45*s,t.x+560*s,t.y+55*s))
        return false
    k := (c.x-t.x)/385
    if k < .4 || k > 3.5 || Abs(c.y-t.y-8*k) > 14*k
        return false
    return {x:t.x, y:t.y, k:k, close:c}
}
FoodPoint(v,dx,dy) => {key:"food", x:v.x+Round(dx*v.k), y:v.y+Round(dy*v.k)}
; Foods run left to right, top to bottom: Onigiri, Dango, Taiyaki, Ramen, Meat on
; Bone, Deluxe Sushi, Fire Curry, Celestial Shaved Ice, Dragon Bun, Cosmic Parfait.
FoodSlot(n) => {x: Mod(n,2) ? -52 : 324, y: [138,202,268,332,398][(n+1)//2]}

FoodColor(f,p) {
    if p.x<0 || p.y<0 || p.x>=f.w || p.y>=f.h
        return ""
    c := NumGet(f.data,4*(p.y*f.w+p.x),"uint")
    r := (c>>16)&255, g := (c>>8)&255, b := c&255
    if r>170 && g>130 && g<215 && b<110
        return "gold"
    if g>135 && g-r>50 && g-b>30
        return "green"
    if r>=65 && r<=125 && Abs(r-g)<22 && b-g>12 && b-g<50
        return "gray"
    return ""
}
; The color most sample points agree on, so a letter under one of them is harmless.
FoodVote(f,v,dx,dy,offsets,need) {
    counts := Map("gold",0,"green",0,"gray",0)
    for o in offsets
        if (color := FoodColor(f,FoodPoint(v,dx+o[1],dy+o[2])))
            counts[color]++
    for color, n in counts
        if n >= need
            return color
    return ""
}
FoodKitchenTab(f,v) => FoodVote(f,v,319,49,[[-52,0],[-40,0],[40,0],[52,0]],3)
FoodBagTab(f,v) => FoodVote(f,v,-69,83,[[-52,0],[-40,0],[40,0],[52,0]],3)

; The Food Bag page, with each food's button as "eat", "none" or "" (unreadable).
FoodPage(f,v) {
    if FoodKitchenTab(f,v) != "gold" || FoodBagTab(f,v) != "gold"
        return false
    page := [], known := 0
    loop 10 {
        s := FoodSlot(A_Index)
        color := FoodVote(f,v,s.x,s.y,[[-30,-6],[30,-6],[-30,5],[30,5],[-27,8],[27,8]],4)
        page.Push(color = "green" ? "eat" : color = "gray" ? "none" : "")
        known += page[A_Index] != ""
    }
    return known >= 8 ? page : false
}

; Green lettering inside a box given in title offsets.
FoodMask(f,v,left,top,right,bottom) {
    a := FoodPoint(v,left,top), z := FoodPoint(v,right,bottom)
    x0 := Max(0,a.x), y0 := Max(0,a.y), x1 := Min(f.w,z.x), y1 := Min(f.h,z.y)
    rows := [], count := 0
    loop Max(0,y1-y0) {
        offset := 4*((y0+A_Index-1)*f.w+x0), line := ""
        loop Max(0,x1-x0) {
            c := NumGet(f.data,offset+4*(A_Index-1),"uint")
            r := (c>>16)&255, g := (c>>8)&255, b := c&255
            hit := g>150 && g-r>60 && g-b>40
            count += hit
            line .= hit ? "1" : "0"
        }
        rows.Push(line)
    }
    return {rows:rows, count:count}
}

; The running food: its slot (0 = none, -1 = not seen) and seconds left (-1 = unreadable).
FoodRunning(f,v) {
    slot := 0
    loop 10 {
        ; The running food's card shows its count and timer in green.
        s := FoodSlot(A_Index), left := Mod(A_Index,2) ? -325 : 51
        if FoodMask(f,v,left,s.y+14,left+230,s.y+28).count > 12 {
            slot := A_Index
            break
        }
    }
    header := FoodMask(f,v,0,80,395,101)
    if header.count <= 12
        return {slot:slot, left:slot ? -1 : 0}
    seconds := FoodSeconds(header.rows)
    return {slot:slot ? slot : -1, left:seconds > 0 ? seconds : -1}
}

; The time at the end of "EATING: ONIGIRI  4:59:31". Under an hour it is "48:59".
FoodSeconds(rows) {
    if !rows.Length
        return -1
    width := StrLen(rows[1]), glyphs := [], start := 0, last := 0
    loop width+1 {
        x := A_Index, lit := false
        if x <= width
            for row in rows
                if SubStr(row,x,1) = "1" {
                    lit := true
                    break
                }
        if lit && !start
            start := x
        else if !lit && start {
            glyph := []
            for row in rows {
                part := SubStr(row,start,x-start)
                if glyph.Length || InStr(part,"1")
                    glyph.Push(part)
            }
            while !InStr(glyph[glyph.Length],"1")
                glyph.Pop()
            ; A gap as wide as a letter is tall starts a new word.
            if glyphs.Length && start-last > rows.Length*.38
                glyphs := []
            glyphs.Push(glyph), last := x, start := 0
        }
    }
    parts := [""]
    for glyph in glyphs {
        if StrLen(glyph[1]) <= glyph.Length*.45
            parts.Push("")
        else if (d := FoodDigit(glyph)) < 0
            return -1
        else
            parts[parts.Length] .= d
    }
    if parts.Length < 2 || parts.Length > 3
        return -1
    seconds := 0
    for i, part in parts {
        if !RegExMatch(part, i = 1 ? "^\d\d?$" : "^[0-5]\d$")
            return -1
        seconds := seconds*60+Integer(part)
    }
    return seconds <= 18060 ? seconds : -1
}
; The digit a glyph looks most like, or -1 when none is close or two are.
FoodDigit(glyph) {
    h := glyph.Length, w := StrLen(glyph[1]), best := 1, second := 1, found := -1
    for digit, sample in FoodDigits {
        sh := sample.Length, sw := StrLen(sample[1])
        if Abs(w*sh/(h*sw)-1) > .35
            continue
        score := (FoodMismatch(glyph,sample)+FoodMismatch(sample,glyph))/2
        if score < best
            second := best, best := score, found := Integer(digit)
        else if score < second
            second := score
    }
    return best < .25 && second-best > .03 ? found : -1
}
; The share of b's pixels that differ when a is stretched over it.
FoodMismatch(a,b) {
    ah := a.Length, aw := StrLen(a[1]), bh := b.Length, bw := StrLen(b[1]), errors := 0
    loop bh {
        ref := b[A_Index], row := a[1+Floor((A_Index-.5)*ah/bh)]
        loop bw
            errors += SubStr(row,1+Floor((A_Index-.5)*aw/bw),1) != SubStr(ref,A_Index,1)
    }
    return errors/(bh*bw)
}

; The sidebar BAG button. Trusted only while PLAY shows, so nothing covers the HUD.
; BAG sits two buttons under the swords. Its own label is too small to read when tiled.
FoodButton(f) {
    if s := f.Swords()
        return {key:"food", x:s.x, y:s.y+Round(s.w*2.6)}
    if f.Side() && (b := f.FindSpan(["bagSide"],0,.15,.11,.65,.006))
        return {key:"food", x:b.x, y:b.y-b.h*2}
    return false
}

; "REPLACE YOUR FOOD?" opens when a different food is running. KEEP and REPLACE IT
; are placed from the title and the popup's own X, 230 px apart on the measured window.
FoodPopup(f) {
    if !(t := FoodTitle(f,"foodReplace",.045))
        return false
    s := t.w/292
    if !(c := FoodClose(f,t.x+170*s,t.y-45*s,t.x+340*s,t.y+55*s))
        return false
    k := (c.x-t.x)/230, keep := 0, swap := 0
    for dx in [-90,90] {
        keep += FoodColor(f,{x:t.x+Round((-116+dx)*k), y:t.y+Round(188*k)}) = "green"
        swap += FoodOrange(f,t.x+Round((117+dx)*k),t.y+Round(188*k))
    }
    return {x:t.x, y:t.y, close:c,
        replace:keep && swap = 2 ? {key:"food", x:t.x+Round(117*k), y:t.y+Round(194*k)} : false}
}
FoodOrange(f,x,y) {
    if x<0 || y<0 || x>=f.w || y>=f.h
        return false
    c := NumGet(f.data,4*(y*f.w+x),"uint")
    return Abs(((c>>16)&255)-214)<30 && Abs(((c>>8)&255)-126)<30 && (c&255)<80
}

; Click, then rest the mouse on the panel's title: a button under it changes color.
FoodPress(id,f,p,rest) {
    Press(id,f,p)
    Glide(id,f.x+rest.x,f.y+rest.y)
}

; One look at the Food Bag page, or false.
FoodLook(id) {
    f := Capture(id)
    if !(v := FoodView(f)) || !(page := FoodPage(f,v))
        return false
    now := FoodRunning(f,v)
    return {f:f, v:v, page:page, slot:now.slot, left:now.left}
}

; From wherever the client is to the Food Bag page.
OpenFoodBag(id) {
    opened := 0, kitchen := 0, bag := 0, dismissed := 0
    loop 20 {
        f := Capture(id)
        if v := FoodView(f) {
            if FoodPage(f,v)
                return true
            if FoodKitchenTab(f,v) != "gold" {
                if kitchen++ >= 3
                    break
                FoodPress(id,f,FoodPoint(v,319,55),v)
            } else if FoodBagTab(f,v) != "gold" {
                ; Kitchen opens on Recipes until the Food Bag has been used once.
                if bag++ >= 3
                    break
                FoodPress(id,f,FoodPoint(v,-69,89),v)
            }
        } else if b := FoodButton(f) {
            if opened++ >= 3
                break
            Press(id,f,b)
        } else if dismissed < 2 && ((p := FoodPopup(f)) || (c := FoodClose(f,f.w*.75,f.h*.02,f.w*.99,f.h*.6))) {
            ; A question or panel left open. This run hasn't clicked EAT yet, so don't answer it.
            Press(id,f,p ? p.close : c)
            dismissed++
        }
        Sleep 350
    }
    if v
        Press(id,f,v.close)
    return false
}

; What is running now. The page can draw its timer late, so "nothing" needs two looks.
ReadFood(id) {
    look := false, empty := 0
    loop 5 {
        if next := FoodLook(id) {
            look := next
            if look.slot > 0 && look.left > 0
                return look
            if !look.slot && !look.left && ++empty = 2
                return look
        }
        Sleep 400
    }
    return look
}

; After a click on EAT: agree to replace another food, then wait for the timer to grow.
WaitForBite(id, food, before, &replaced) {
    asked := 0
    loop 14 {
        f := Capture(id)
        if p := FoodPopup(f) {
            if asked++ >= 2 {
                Press(id,f,p.close)
                return false
            }
            if p.replace {
                FoodPress(id,f,p.replace,p)
                replaced := true
            }
        } else if (v := FoodView(f)) && (page := FoodPage(f,v)) {
            now := FoodRunning(f,v)
            ; Each food adds an hour, up to five in all.
            if now.slot = food && now.left > Min(before+1800,17700)
                return {f:f, v:v, page:page, slot:now.slot, left:now.left}
        }
        Sleep 350
    }
    return false
}

EatFood(id, food, hours) {
    if !OpenFoodBag(id) || !(look := ReadFood(id))
        return 46
    eaten := 0, replaced := false, problem := 0
    ; Up to five minutes short counts as full, so a fresh meal isn't topped up again.
    while eaten < hours && !(look.slot = food && look.left >= hours*3600-300) {
        if look.slot = food && look.left < 0 {
            problem := 48
            break
        }
        ; The "YUM!" message can cover a button for a moment.
        loop 8 {
            if look.page[food] != ""
                break
            Sleep 400
            if next := FoodLook(id)
                look := next
        }
        if look.page[food] != "eat" {
            if !eaten
                problem := look.page[food] = "none" ? 40 : 47
            break
        }
        s := FoodSlot(food), before := look.slot = food ? look.left : 0
        FoodPress(id,look.f,FoodPoint(look.v,s.x,s.y),look.v)
        if next := WaitForBite(id,food,before,&replaced) {
            look := next, eaten++
            continue
        }
        ; Past four hours the game may simply refuse another one.
        if before < 14400
            problem := 49
        break
    }
    Press(id,look.f,look.v.close)
    return problem ? problem : 1000*(1+eaten)+(replaced ? 500 : 0)+Min(499,Ceil(look.left/60))
}
