; Pixelmas event: PIXELMAS > RAID > Blizzard > PLAY SOLO. The raid itself uses the normal raid screen.
; Offsets are from the top center of the red PIXELMAS banner, measured where the banner is 337 px wide
; (a 928 x 599 client). Everything scales with that width.
; Any other raid is left first, so an account does not stay in its normal raid all event long.
; Exit codes: 50 raid started, 51 already in this raid, 52 not on the wave screen, 53 no PIXELMAS button,
; 54 menu did not open, 55 raid tab or Blizzard not reached, 56 PLAY SOLO clicked but no raid seen,
; 57 another raid could not be left, 58 in a raid that could not be read.

Labels["pixelmas"] := ["11111111000001111111001100000110011111111100011100000001100000110000111100000011111000",
    "11100001000000011100001100000110011000000000011100000001100000110000100100000010001000",
    "11100001100000011100000111011100011000000000011100000001110011110001100110001110001100",
    "11100001100000011100000111111100011000000000011100000001111111110011000001101110000000",
    "11100001100000011100000001111000011000000000011100000001111111110011000001100110000000",
    "11100001100000011100000001111000011111111000011100000001111111110011000001100000000100",
    "11111111000000011100000111111100011000000000011100000001100100110011111111100000000111",
    "11100000000000011100000111011100011000000000011100000001100000110011000011101110000111",
    "11100000000000011100001110001110011000000000011100000001100000110011000001100010000100",
    "11100000000001111111001100000110011111111100011111111001100000110011000001100011111100"]

; The word under RAID BOSS on a tiled, a middle and a full window. Only this event has a Blizzard difficulty.
Labels["blizzardS"] := ["1110010000110111101110011011111110",
    "1001010000100011000110101110011101",
    "1111010000100010001100111111100101",
    "1110011100110111001110101110111110"]
Labels["blizzardM"] := ["111110011000001111101111101111110011100111110011110",
    "110010011000000110000001100000110010110110010010011",
    "110011011000000110000011000001100100010110011010001",
    "110010011000000110000110000111000100010110011010001",
    "110011011000000110001100000110000111110111110010011",
    "111110011111001111101111101111110100010110111011110"]
Labels["blizzardL"] := ["1111111100001100000000111111110111111111001111111110001111000011111111000111111000",
    "1110001100001100000000001110000000001111000000111110001101000011100001000110011000",
    "1110001110001100000000000110000000001111000000011110011101110011100001100110001100",
    "1110001110001100000000000110000000011110000001111000110000111011100001100110000111",
    "1110001110001100000000000110000000111100000011110000110000111011100011100110000111",
    "1111111100001100000000000110000001111000000011110000110000111011100111100110000111",
    "1110001110001100000000000110000011110000000111100000111111111011111110000110000111",
    "1110001110001100000000000110000111100000001110000000110000111011101111000110001100",
    "1110001110001100000000001110000111100000001111000000110000111011101111000110011100",
    "1111111100001111111000111111110111111111001111111110110000111011100111100111111000"]

; The blue button above SUMMON. It is dimmed, and so not found, while a panel is open.
PixelButton(f) => f.Find(["pixelmas"], .888, .69, .995, .91)

PixelView(f) {
    if !(t := TitleBand(f))
        return false
    k := t.w/337
    At(dx,dy) => {key:"pixelmas", x:Round(t.x+dx*k), y:Round(t.y+dy*k)}
    Colors(rgb,points*) {
        for p in points
            if !Near(f, t.x+p[1]*k, t.y+p[2]*k, rgb)
                return false
        return true
    }
    ; The RAID tab is red while selected and teal otherwise. No other panel has it below a red banner.
    raid := Colors(0xCD2345,[-88,86],[-66,86],[-50,86])
    if !Colors(0xC93B43,[290,26],[318,26]) || !raid && !Colors(0x224757,[-88,86],[-66,86],[-50,86])
        return false
    v := {raid:raid, level:0, ready:false, tab:At(-74,100), next:At(281,250), solo:At(-201,393), close:At(304,26)}
    if !raid
        return v
    head := [[150,135],[40,133],[170,146]], arrow := [[281,150],[281,190],[281,300],[281,340]]
    if Colors(0x51817A,head*) && Colors(0xD63B5C,arrow*)
        v.level := 1   ; Normal, red arrow on to Nightmare
    else if Colors(0x93396D,head*) && Colors(0x8F4CD6,arrow*)
        v.level := 2   ; Nightmare, purple arrow on to Blizzard
    else if Colors(0x6D42AE,head*) && Colors(0x5C5471,arrow*)
        v.level := 3   ; Blizzard, gray arrow: nothing after it
    v.ready := v.level = 3 && Colors(0xD6B03B,[-285,381],[-125,381],[-285,398],[-125,398])
    return v
}

; The gray difficulty under RAID BOSS, left of the raid timer: its width in title widths, and how much
; its lettering differs from BLIZZARD (0 to 1). Its place and size follow from the title t.
RaidWord(f,t) {
    x0 := Max(0,Round(t.x-.95*t.w)), y0 := Round(t.y+.12*t.w), width := Round(.45*t.w), height := Round(.12*t.w)
    if y0+height > f.h || x0+width > f.w
        return false
    ; Small windows blur the lettering, so the cutoff is halfway between the panel and the brightest gray.
    Gray(x,y) {
        c := NumGet(f.data,4*((y0+y-1)*f.w+x0+x-1),"uint"), r := (c>>16)&255
        return (c&255) >= r ? r : 0
    }
    peak := 0
    loop height {
        y := A_Index
        loop width
            peak := Max(peak,Gray(A_Index,y))
    }
    if peak < 85
        return false
    cut := 45+(peak-45)*.5, lines := [], used := Map()
    loop height {
        line := "", y := A_Index
        loop width {
            hit := Gray(A_Index,y) > cut
            line .= hit ? "1" : "0"
            if hit
                used[A_Index] := true
        }
        lines.Push(line)
    }
    first := 0, last := 0
    loop width {
        if used.Has(A_Index)
            first := first ? first : A_Index, last := A_Index
        else if first && A_Index-last >= .06*t.w {
            ; The space before the timer is .08 or more, gaps between letters .04 at most.
            if last-first >= .02*t.w
                break
            first := 0   ; only a speck of the panel's edge
        }
    }
    rows := [], w := last-first+1
    for line in lines
        if first && InStr(part := SubStr(line,first,w),"1")
            rows.Push(part)
    if rows.Length < 3 || w < .1*t.w
        return false
    diff := 1
    for key in ["blizzardS","blizzardM","blizzardL"] {
        sample := Labels[key], sw := StrLen(sample[1]), sh := sample.Length, errors := 0
        loop sh {
            ref := sample[A_Index], row := rows[1+Floor((A_Index-.5)*rows.Length/sh)]
            loop sw
                errors += SubStr(row,1+Floor((A_Index-.5)*w/sw),1) != SubStr(ref,A_Index,1)
        }
        diff := Min(diff,errors/(sw*sh))
    }
    return {width:w/t.w, diff:diff}
}

; The raid on screen: "blizzard" for the event raid, "event" for its cleared popup, "other" for any other raid
; or difficulty, "cleared" for the popup of those, or "" when that cannot be read.
RaidLevel(f) {
    if !(t := RaidHud(f))
        return ClearedLeaveRight(f) ? "cleared" : ClearedLeaveLeft(f) ? "event" : ""
    if !(word := RaidWord(f,t))
        return ""
    ; Measured: Blizzard is .25 to .30 wide and differs by .14 at most, or .38 in a blurred picture. Abyss is
    ; .20 to .22 wide and differs by .43 or more. Anything in between is not acted on.
    wide := word.width > .235
    return wide && word.diff <= .38 ? "blizzard" : word.diff >= (wide ? .46 : .42) ? "other" : ""
}

; Watch the raid on screen. Returns 51 for the event raid, 0 for another raid that can be left, 53 when the
; event is over, or 58. Another raid has to read that way five times in a row, and the PIXELMAS button has to
; be there: without the event, its account would be left standing on waves.
RunningRaid(id) {
    others := 0, button := false, code := 58, start := A_TickCount, cleared := 0
    loop {
        f := Capture(id), level := RaidLevel(f)
        if level = "blizzard"
            return 51
        button := button || PixelButton(f)
        others := level = "other" || level = "cleared" ? others+1 : 0
        ; The popup dims the button. When it outstays the Auto Raid countdown, that raid is simply over.
        cleared := level != "cleared" ? 0 : cleared ? cleared : A_TickCount
        if others >= 5 && (button || cleared && A_TickCount-cleared > 9000)
            return 0
        if level = "event"
            code := 51
        else if level = "other" && others >= 5
            code := 53
        if A_TickCount-start > (cleared ? 15000 : 5500)
            return code
        Sleep 250
    }
}

EnterPixelmas(id) {
    ; An open panel hides whether a raid is running, so start from the plain game screen.
    PixelQuit(id,0)
    last := "", retryAt := 0, retried := false, waits := 0, switched := false
    loop 40 {
        f := Capture(id)
        if v := PixelView(f) {
            if last = ""
                return 55
            if v.ready {
                Press(id,f,v.solo)
                loop 24 {
                    if RaidHud(Capture(id))
                        return 50
                    Sleep 350
                }
                return PixelQuit(id,56)
            }
            step := !v.raid ? "tab" : v.level = 1 || v.level = 2 ? "level" v.level : ""
            point := step = "tab" ? v.tab : v.next, failed := 55
        } else if RaidHud(f) || RaidClearedLeave(f) {
            if last != ""
                return 51
            if code := RunningRaid(id)
                return code
            if switched || !LeaveRaid(id,Capture(id))
                return 57
            switched := true
            loop 12 {
                f := Capture(id)
                if WaveHud(f) && PixelButton(f)
                    break
                Sleep 250
            }
            continue
        } else if last = "" || last = "menu" {
            if !WaveHud(f) && last = ""
                return 52
            if !(point := PixelButton(f)) && last = ""
                return 53
            step := point ? "menu" : "", failed := 54
        } else {
            step := "", failed := 55
        }
        ; A page can take a moment to change, so click the same thing again only after a pause, and only once.
        if step != "" && step != last {
            Press(id,f,point)
            last := step, retryAt := A_TickCount+1500, retried := false, waits := 0
        } else if A_TickCount >= retryAt {
            if step != "" && !retried {
                Press(id,f,point)
                retryAt := A_TickCount+1500, retried := true
            } else if ++waits > 6 {
                return PixelQuit(id,failed)
            }
        }
        Sleep 250
    }
    return PixelQuit(id,55)
}

; Leave no panel open, or the next Boss Rush check could not see PLAY.
PixelQuit(id,code) {
    f := Capture(id)
    if v := PixelView(f)
        Press(id,f,v.close)
    return code
}
