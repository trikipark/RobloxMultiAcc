#Requires AutoHotkey v2.0
#SingleInstance Off
#NoTrayIcon
#Warn VarUnset, StdOut
#Include ..\BossLabels.ahk
#Include ..\RaidLabels.ahk
#Include ..\Vision.ahk
#Include ..\FoodLabels.ahk
#Include ..\Food.ahk

; The game centers its panels, so the Bag sits elsewhere in every window shape. x and y
; are its title, k the panel's scale, text the lettering's. No screen or input is used.
Shapes := [{name:"tiled", w:917, h:617, x:456, y:93, k:1, text:1},
    {name:"tall", w:944, h:1041, x:471, y:286, k:1.018, text:1},
    {name:"maximized", w:1918, h:1078, x:958, y:83, k:2.023, text:1.7}]
shape := Shapes[1]
class Fixture extends Frame {
    __New() {
        this.x := this.y := 0
        this.w := shape.w, this.h := shape.h
        this.pixels := Buffer(this.w*this.h*4,0)
        this.data := this.pixels.Ptr
    }
    Box(x,y,w,h,c) {
        x := Round(x), y := Round(y), w := Round(w), h := Round(h), first := this.data+4*(y*this.w+x)
        loop w
            NumPut("uint",c,first+4*(A_Index-1))
        loop h-1
            DllCall("RtlMoveMemory","ptr",first+4*this.w*A_Index,"ptr",first,"uptr",4*w)
        return this
    }
    ; A box given from the Bag's title in measured pixels.
    Part(dx,dy,w,h,c) => this.Box(shape.x+dx*shape.k,shape.y+dy*shape.k,w*shape.k,h*shape.k,c)
    ; Paint a sample's lit pixels, stretched to the wanted height, from its left edge or center.
    Draw(sample,x,y,c,h,centered := false) {
        sh := sample.Length, sw := StrLen(sample[1]), h := Round(h), w := Round(sw*h/sh)
        if centered
            x := Round(x-w/2), y := Round(y-h/2)
        loop h {
            row := sample[1+Floor((A_Index-.5)*sh/h)], line := this.data+4*((Round(y)+A_Index-1)*this.w+Round(x))
            loop w
                if SubStr(row,1+Floor((A_Index-.5)*sw/w),1) = "1"
                    NumPut("uint",c,line+4*(A_Index-1))
        }
        return w
    }
    ; A gold banner with its title, and the red X beside it.
    Banner(key,dx,dy,xButton,height) {
        this.Part(dx-172,dy-18,344,36,GOLD)
        this.Draw(Labels[key],shape.x+dx*shape.k,shape.y+dy*shape.k,0xffffff,height*shape.text,true)
        return this.Part(dx+xButton-20,dy-9,40,30,0xcc3a40)
    }
}

GOLD := 0xd6b03b, GREEN := 0x53b964, GRAY := 0x5a5273, LETTERS := 0x57e070, ORANGE := 0xd67e22

; A Bag window on the Food Bag page. states: e = EAT, n = NONE, one letter a food.
; left: seconds on the running food, 0 for none. slot: which food that is.
Bag(states := "enenneeeen", left := 0, kitchen := true, foodTab := true, slot := 1) {
    f := Fixture().Banner("bagTitle",0,0,385,14)
    f.Part(258,38,123,29,kitchen ? GOLD : GRAY)
    if kitchen {
        f.Part(-129,74,120,27,foodTab ? GOLD : GRAY)
        if left
            Clock(f,left)
    }
    if kitchen && foodTab {
        loop StrLen(states) {
            s := FoodSlot(A_Index)
            f.Part(s.x-33,s.y-12,67,24,SubStr(states,A_Index,1) = "e" ? GREEN : GRAY)
        }
        if left {
            s := FoodSlot(slot)
            f.Part(Mod(slot,2) ? -320 : 56,s.y+16,90,8,LETTERS)
        }
    }
    return f
}
Clock(f,seconds) {
    ; The game drops the hour below 60 minutes.
    text := seconds < 3600 ? Format("{}:{:02}",seconds//60,Mod(seconds,60)) : Format("{}:{:02}:{:02}",seconds//3600,Mod(seconds//60,60),Mod(seconds,60))
    k := shape.k, x := shape.x+167*k, y := shape.y+86*k, h := Round(8*shape.text)
    loop 6                       ; the words before the time
        f.Box(x,y,7*k,h,LETTERS), x += 12*k
    x += 12*k
    loop parse text {
        if A_LoopField = ":" {
            f.Box(x,y+h*.15,2*k,h*.25,LETTERS).Box(x,y+h*.6,2*k,h*.25,LETTERS)
            x += 5*k
        } else {
            x += f.Draw(FoodDigits[A_LoopField],x,y,LETTERS,h)+3*k
        }
    }
}
Popup(answers := true) {
    f := Fixture().Banner("foodReplace",-1,99,230,14)
    if answers
        f.Part(-226,272,219,46,GREEN).Part(7,272,219,46,ORANGE)
    return f
}
Running(slot,left) => Bag(,left,,,slot)
; The swords, as the PLAY button shows them. Nothing else of the HUD matters here.
Wave() {
    r := Round(47*shape.k), y := Round(121*shape.k)
    return Fixture().Box(5,y,r,1,0xd65143).Box(5+r*.13,y-r*.64,r*.75,r*.32,0xffffff).Box(5+r*.13,y-r*.32,r*.75,r*.26,0xf0b020)
}

; Name the button a click landed on. Anything off target shows its coordinates.
Press(id,f,p) {
    global clicks
    name := p.x "," p.y
    for spot in Spots
        if Abs(p.x-shape.x-spot[2]*shape.k) <= 8*shape.k && Abs(p.y-shape.y-spot[3]*shape.k) <= 8*shape.k
            name := spot[1]
    b := 5+Round(47*shape.k)//2
    if Abs(p.x-b) <= 6*shape.k && Abs(p.y-232*shape.k) <= 14*shape.k
        name := "bag"
    clicks .= name " "
}
Spots := [["kitchen",319,55],["foodtab",-69,89],["close",385,6],["replace",116,293],["notnow",229,105],["onigiri",-52,138],["taiyaki",-52,202],["dragonbun",-52,398],["dango",324,138]]
; The mouse must come to rest on a title, never on a button.
Glide(id,x,y) {
    if Abs(x-shape.x) > 5*shape.k || Min(Abs(y-shape.y),Abs(y-shape.y-99*shape.k)) > 5*shape.k
        throw Error("Mouse left at " x "," y)
}
Capture(id) => queue.RemoveAt(1)
Sleep(ms) => 0          ; the frames are queued, so there is nothing to wait for
Run(expected,wanted,food := 1,hours := 1) {
    global clicks
    got := EatFood(0,food,hours)
    if got != expected || Trim(clicks) != wanted || queue.Length
        throw Error("Expected code " expected " [" wanted "] but got " got " [" clicks "] with " queue.Length " frames left")
    clicks := ""
}
Same(what,got,expected) {
    if got != expected
        throw Error(what ": expected " expected " but got " got)
}

; Timers cut from real screenshots: a tall window, two tiled ones, then larger ones.
RealTimers := [
    {seconds:2232, rows:["01111110011111111000000000000001100000111110",
        "00001100011000011000110000000011100001100011",
        "00011000000000110000110000000001100000000111",
        "00111100000001000000000000000001100000000110",
        "00000110000010000000000000000001100000011110",
        "00000110000110000000110000000001100000110000",
        "11000110000110000000110000000001100001110000",
        "01111100000110000000000000000111111001111111"]},
    {seconds:2939, rows:["00011100001111000000000000011111110000111110",
        "00111100011000010000110000011000000001100011",
        "01101100011100010000110000011111110001100011",
        "01001100001100000000000000000000010000111111",
        "11001100000011100000000000000000011000000011",
        "11111110010011111000110000000000011000000011",
        "00001100010000011000110000001000011000000110",
        "00001100001111110000000000000111110000111100"]},
    {seconds:17261, rows:["000111000000000000000011100111111110000000000000011110000001100",
        "001111000001100000001111100110000110000110000000111110000011100",
        "011011000001100000011001100000001100000110000001101110000001100",
        "010011000000000000010001100000011000000000000001000110000001100",
        "110011000000000000110001100000010000000000000011000110000001100",
        "111111100001100000111111110000110000000110000011111111000001100",
        "000011000001100000000001100000110000000110000000000110000001100",
        "000011000000000000000001100000110000000000000000000110001111111"]},
    {seconds:15806, rows:["000001111000000000000000000011111110000001111111110000000000000000011111111000000011111100",
        "000111111000000000000000001111111111100001111111110000000000000001111111111100000011111100",
        "000111111000000011100000001110000011100000000011100000011100000001110000011100001110000000",
        "011100111000000011100000000000001111100000001110000000011100000000000000111100111000000000",
        "011000111000000011100000000001111110000000011111000000011100000000001111111000111111111100",
        "111000111000000000000000000001111110000000000001100000000000000000001111110000111111111100",
        "111111111110000000000000000011111100000000000001110000000000000000011111100000111000000100",
        "111111111110000011100000000111100000000111000001110000011100000000111100000000111000000111",
        "000000111000000011100000001111100000000111000001110000011100000001111100000000111000000111",
        "000000111000000011100000001111111111100001111111100000011100000001111111111100011111111110",
        "000000111000000000000000001111111111100001111111100000000000000001111111111100001111111100"]},
    {seconds:17971, rows:["000001111000000000000000001111111110000001111111100000000000000000011111111100000001110000",
        "000111111000000000000000001111111110000111111111110000000000000000011111111100000011110000",
        "000111111000000011100000001110000000000111000001110000011100000000000000111000000011110000",
        "011100111000000011100000001111111110000111000001110000011100000000000011100000000001110000",
        "011000111000000011100000001111111111100001111111110000011100000000000111110000000001110000",
        "111000111000000000000000000000000011100001111111110000000000000000000000011000000001110000",
        "111111111110000000000000000000000011100000000001110000000000000000000000011100000001110000",
        "111111111110000011100000001110000011100000000001110000011100000001110000011100000001110000",
        "000000111000000011100000001110000011100000000011100000011100000001110000011100000001110000",
        "000000111000000011100000000011111110000001111110000000011100000000011111111000001111111110",
        "000000111000000000000000000011111110000001111110000000000000000000011111111000001111111111"]},
    {seconds:17796, rows:["000001111000000000000000001111111110000000111111100000000000000000011111111100000011111100",
        "000111111000000000000000001111111110000000111111000000000000000000011111111100000011111100",
        "000111111000000011100000001110000000000001110000000000011100000000000000111000001110000000",
        "011100111000000011100000001111111110000111000000000000011100000000000011100000111000000000",
        "011000111000000011100000001111111111100111111111000000011100000000000111110000111111111100",
        "111000111000000000000000000000000011100111111111100000000000000000000000011000111111111100",
        "111111111110000000000000000000000011100111000001100000000000000000000000011100111000000100",
        "111111111110000011100000001110000011100111000001110000011100000001110000011100111000000111",
        "000000111000000011100000001110000011100111000001110000011100000001110000011100111000000111",
        "000000111000000011100000000011111110000111111111110000011100000000011111111000011111111110",
        "000000111000000000000000000011111110000001111111100000000000000000011111111000001111111100"]},
    {seconds:17434, rows:["000001111000000000000000001111111110000000111110000000000000000000011111111100000001111100",
        "000111111000000000000000001111111110000001111111100000000000000000011111111100000011111100",
        "000111111000000011100000001110000000000001000011100000011100000000000000111000000011111100",
        "011100111000000011100000001111111110000111000001110000011100000000000011100000001110011100",
        "011000111000000011100000001111111111100111000001110000011100000000000111110000001100011100",
        "111000111000000000000000000000000011100111000001110000000000000000000000011000111000011100",
        "111111111110000000000000000000000011100111000001110000000000000000000000011100111111111111",
        "111111111110000011100000001110000011100111000001110000011100000001110000011100011111111110",
        "000000111000000011100000001110000011100001110001100000011100000001110000011100000000011100",
        "000000111000000011100000000011111110000000111110000000011100000000011111111000000000011100",
        "000000111000000000000000000011111110000000111110000000000000000000011111111000000000011100"]}
]

Check() {
    global queue
    for seconds in [59,69,540,600,2939,3599,3600,4523,7384,9012,12345,15806,17261,17971,18000] {
        f := Running(3,seconds), now := FoodRunning(f,FoodView(f))
        Same("Time " seconds,now.slot " " now.left,"3 " seconds)
    }
    loop 10 {
        f := Running(A_Index,4000), now := FoodRunning(f,FoodView(f))
        Same("Running food",now.slot,A_Index)
    }
    f := Bag(), now := FoodRunning(f,FoodView(f))
    Same("No food running",now.slot " " now.left,"0 0")
    f := Bag().Part(244,86,40,8,LETTERS), now := FoodRunning(f,FoodView(f))
    Same("Unreadable time",now.slot " " now.left,"-1 -1")
    if FoodView(Wave()) || FoodButton(Bag()) || FoodView(Popup()) || FoodPopup(Bag()) || FoodPopup(Wave())
        throw Error("Mixed up the HUD, the Bag and the popup")

    ; A new client: Bag opens on All, Kitchen on Recipes, then the Food Bag tab.
    queue := [Wave(),Bag(,,false),Bag(,,,false),Bag(),Bag(),Bag(),Running(1,3599)]
    Run(2060,"bag kitchen foodtab onigiri close")
    ; Once it has been used, Kitchen goes straight to the Food Bag.
    queue := [Wave(),Bag(,,false),Bag(),Bag(),Bag(),Running(1,3599)]
    Run(2060,"bag kitchen onigiri close")
    ; The Bag was already open, on Recipes with a food running.
    queue := [Bag(,2232,,false),Running(3,2230),Running(3,2229),Running(3,5828)]
    Run(2098,"foodtab taiyaki close",3)
    ; A slow window gets the same click again.
    queue := [Wave(),Wave(),Bag(,,false),Bag(,,false),Bag(,,false),Bag(,,,false),Bag(,,,false),Bag(),Running(1,7200)]
    Run(1120,"bag bag kitchen kitchen kitchen foodtab foodtab close",1,2)
    ; Nothing running: five bites, each adding an hour.
    queue := [Bag(),Bag(),Bag(),Running(1,3600),Running(1,7198),Running(1,10797),Running(1,14396),Running(1,17995)]
    Run(6300,"onigiri onigiri onigiri onigiri onigiri close",1,5)
    ; The right food is topped up to its hours, and left alone once there.
    queue := [Bag(),Running(1,2939),Running(1,6539),Running(1,10138),Running(1,13737)]
    Run(4229,"onigiri onigiri onigiri close",1,3)
    queue := [Bag(),Running(1,15806),Running(1,17998)]
    Run(2300,"onigiri close",1,5)
    for left in [10790,13000] {
        queue := [Bag(),Running(1,left)]
        Run(1000+Ceil(left/60),"close",1,3)
    }
    ; A different food is replaced, then filled up.
    queue := [Bag(),Running(3,2939),Popup(),Running(1,3599),Running(1,7198)]
    Run(3620,"onigiri replace onigiri close",1,2)
    ; Even one with more time left, and when the page still shows the old food for a moment.
    queue := [Bag(),Running(3,17261),Running(3,17260),Popup(),Running(3,17258),Running(9,3599)]
    Run(2560,"dragonbun replace close",9,1)
    ; The page draws the timer late.
    queue := [Bag(),Bag(),Running(1,7200)]
    Run(1120,"close",1,2)
    ; None of the chosen food: the other one keeps running.
    queue := [Bag(),Running(3,2939)]
    Run(40,"close",2,5)
    ; It ran out after two of three.
    queue := [Bag(),Bag(),Bag(),Running(1,3599),Bag("nnenneeeen",7198)]
    Run(3120,"onigiri onigiri close",1,3)
    ; A click that changes nothing is reported, never repeated.
    queue := [Bag(),Bag(),Bag()]
    still := Bag()
    loop 14
        queue.Push(still)
    Run(49,"dragonbun close",9,3)
    ; The game refusing a food near five hours is not a problem.
    still := Running(1,16000), queue := [Bag()]
    loop 15
        queue.Push(still)
    Run(1267,"onigiri close",1,5)
    ; A question left open is closed, not answered. So is one without readable buttons.
    queue := [Popup(),Bag(),Running(1,7200)]
    Run(1120,"notnow close",1,2)
    queue := [Bag(),Running(3,2939),Popup(false),Popup(false),Popup(false)]
    Run(49,"onigiri notnow close",1,2)
    ; Another panel is closed first; a Bag that never opens gives up.
    panel := Fixture().Part(365,-9,40,30,0xcc3a40)
    queue := [panel,Wave(),Wave(),Wave(),Wave()]
    Run(46,"close bag bag bag")
}

try {
    clicks := ""
    for shot in RealTimers {
        rows := [], pad := Format("{:0" StrLen(shot.rows[1])+4 "}",0)
        loop 6
            rows.Push(pad)
        for row in shot.rows
            rows.Push(row "0000")
        loop 6
            rows.Push(pad)
        Same("Real timer",FoodSeconds(rows),shot.seconds)
    }
    only := A_Args.Length ? A_Args[1] : ""
    for shape in Shapes
        if !only || only = shape.name {
            Check()
            FileAppend("Auto Feed clicking checks passed, " shape.name " window`n", "*")
        }
    ExitApp 0
} catch as err {
    FileAppend(shape.name " window, line " err.Line ": " err.Message "`n", "*")
    ExitApp 1
}
