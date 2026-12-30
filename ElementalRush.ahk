; Elemental Rush auto-retry: clicks TRY AGAIN on VICTORY! or DEFEATED... popups.
; Stops without clicking (leaving the Victory popup open) when out of keys.
; Exit codes:
;   60 = Victory popup seen, TRY AGAIN clicked, modal closed
;   61 = Defeated popup seen, TRY AGAIN clicked, modal closed
;   62 = Out of keys (NO FREE WINS LEFT or red notice after TRY AGAIN); modal left open
;   63 = TRY AGAIN clicked twice, modal still open without out-of-keys signal
;   64 = No Elemental Rush popup visible

ElementalRedNotice(f, b) {
    y0 := Max(0, Round(b.y + 0.96 * b.w)), y1 := Min(f.h - 1, Round(b.y + 1.20 * b.w))
    x0 := Max(0, Round(b.x - 0.68 * b.w)), x1 := Min(f.w - 1, Round(b.x + 0.68 * b.w))
    if y1 <= y0 || x1 <= x0
        return false
    cnt := 0, scale := b.w / 342
    minPx := Max(20, Round(scale * scale * 45))
    y := y0
    while y <= y1 {
        rowOff := y * f.w
        x := x0
        while x <= x1 {
            c := NumGet(f.data, 4 * (rowOff + x), "uint")
            r := (c >> 16) & 255, g := (c >> 8) & 255, bl := c & 255
            if r > 180 && g < 90 && bl < 95 && r > g * 2 {
                if ++cnt >= minPx
                    return true
            }
            x++
        }
        y++
    }
    return false
}

ElementalNoKeys(f, b) {
    if ElementalRedNotice(f, b)
        return true
    ; Gold line 2 inside the Victory modal:
    ;   646 keys: "A WIN USES 1 KEY - YOU HAVE 646" (narrow, 0 px in outer margins)
    ;   0 keys:   "NO FREE WINS LEFT - YOU NEED AN ELEMENTAL KEY" (wide, many px in both outer margins)
    y0 := Max(0, Round(b.y + 0.842 * b.w)), y1 := Min(f.h - 1, Round(b.y + 0.874 * b.w))
    lx0 := Max(0, Round(b.x - 0.62 * b.w)), lx1 := Min(f.w - 1, Round(b.x - 0.48 * b.w))
    rx0 := Max(0, Round(b.x + 0.48 * b.w)), rx1 := Min(f.w - 1, Round(b.x + 0.62 * b.w))
    if y1 <= y0 || lx1 <= lx0 || rx1 <= rx0
        return false
    scale := b.w / 342
    minPx := Max(6, Round(scale * scale * 18))
    leftCnt := 0, rightCnt := 0
    y := y0
    while y <= y1 {
        rowOff := y * f.w
        x := lx0
        while x <= lx1 {
            c := NumGet(f.data, 4 * (rowOff + x), "uint")
            r := (c >> 16) & 255, g := (c >> 8) & 255, bl := c & 255
            if r > 180 && g > 140 && bl < 130 && (r - bl) > 50
                leftCnt++
            x++
        }
        x := rx0
        while x <= rx1 {
            c := NumGet(f.data, 4 * (rowOff + x), "uint")
            r := (c >> 16) & 255, g := (c >> 8) & 255, bl := c & 255
            if r > 180 && g > 140 && bl < 130 && (r - bl) > 50
                rightCnt++
            x++
        }
        if leftCnt >= minPx && rightCnt >= minPx
            return true
        y++
    }
    return false
}

ElementalModal(f) {
    for gold in [true, false] {
        b := TitleBand(f, gold)
        if !b || b.w < 140
            continue
        ok := true
        for dy in [0.649, 0.719] {
            y := b.y + dy * b.w
            for dx in [-0.50, -0.411, -0.32]
                if !Near(f, b.x + dx * b.w, y, 0xD48022, 48) {
                    ok := false
                    break
                }
            if !ok
                break
            for dx in [-0.10, 0.0, 0.10]
                if !Near(f, b.x + dx * b.w, y, 0x7D54D5, 48) {
                    ok := false
                    break
                }
            if !ok
                break
            for dx in [0.32, 0.411, 0.50]
                if !Near(f, b.x + dx * b.w, y, 0x329F66, 48) {
                    ok := false
                    break
                }
            if !ok
                break
        }
        if !ok
            continue
        return {
            kind: gold ? "victory" : "defeated",
            band: b,
            noKeys: gold ? ElementalNoKeys(f, b) : false,
            retry: {key: "elementalRetry", x: Round(b.x - 0.411 * b.w), y: Round(b.y + 0.684 * b.w)},
            infinite: {key: "elementalInfinite", x: Round(b.x + 0.411 * b.w), y: Round(b.y + 0.684 * b.w)}
        }
    }
    return false
}

RunElementalRush(id, focusFirst := false) {
    if !WinActive(id) || WinGetProcessName(id) != "RobloxPlayerBeta.exe"
        return 13
    if focusFirst
        FocusCaption(id)
    f := Capture(id)
    m := ElementalModal(f)
    if !m {
        Sleep 200
        f := Capture(id)
        m := ElementalModal(f)
        if !m
            return 64
    }
    if m.noKeys
        return 62
    kind := m.kind
    loop 2 {
        Press(id, f, m.retry)
        nf := 0, nm := false
        loop 7 {
            Sleep 300
            nf := Capture(id)
            nm := ElementalModal(nf)
            if !nm
                return kind = "victory" ? 60 : 61
            if nm.kind = "victory" && nm.noKeys
                return 62
        }
        f := nf, m := nm
    }
    return (m && m.kind = "victory" && m.noKeys) ? 62 : 63
}
