unit UnixWindowState;

{$IFDEF FPC}
{$mode delphiunicode}
{$ENDIF}

{ Places the main window and remembers where it was, separately for every display: the
  counterpart of AppWindowState and the geometry half of AppBar on macOS and Linux, with the
  same keys in the state file and the same policy. A display is known by its system UUID on
  macOS and by its connector on Linux.

    dispmode, lastmon
    mon.<key>.win / .work                       Normal: rect + 1|3 (plain|zoomed), work area
    mon.<key>.kioskfull / .kioskrect / .kioskwork   Kiosk: fullscreen flag, restored rect }

interface

type
    TWindowMode = (wmKiosk, wmNormal);

{ The mode the last run ended in; False when there is none saved. }
function loadWindowMode(out aMode: TWindowMode): Boolean;

{ Puts the still hidden window where it should open. }
procedure placeAtStartup(aMode: TWindowMode);

{ Zooms the window that has just been shown, if it was left zoomed. }
procedure finishStartup();

{ Runtime switch: the window stays on its display and takes the layout remembered there. }
procedure switchMode(aMode: TWindowMode);
function currentMode(): TWindowMode;

{ Kiosk: fullscreen <-> restored. }
procedure toggleKioskFull();

{ Shell events: a move/resize has ended; the set of displays has changed. }
procedure windowSettled();
procedure displaysChanged();

{ Writes the current layout down (exit, leaving Normal mode). }
procedure flushWindowState();

implementation

uses
    Types, SysUtils, AppGeometry, AppStateStore, UnixShell;

const
    PLAIN  = 1;                        // same numbers as SW_SHOWNORMAL / SW_SHOWMAXIMIZED
    ZOOMED = 3;

type
    TScreen = record
        key: string;
        frame: TRect;
        work: TRect;
    end;

var
    gMode: TWindowMode = wmNormal;
    gKioskFull: Boolean = True;
    gShown: Boolean = False;           // nothing is recorded before the window is shown
    gZoomLater: Boolean = False;
    gPlainRect: TRect;                 // the last rect while not zoomed
    gLastRect: TRect;                  // rect and display at the last settled moment
    gLastKey: string = '';

{*******************************************************************************
* screenAt
*******************************************************************************}
function screenAt(aIndex: Integer; out aScreen: TScreen): Boolean;
var
    key: array[0..63] of AnsiChar;
begin
    Result := ac_screen_info(aIndex, @key[0], SizeOf(key), aScreen.frame, aScreen.work) <> 0;
    if Result then
        aScreen.key := string(AnsiString(PAnsiChar(@key[0])));
end;

{*******************************************************************************
* screenByKey
*******************************************************************************}
function screenByKey(const aKey: string; out aScreen: TScreen): Boolean;
var
    i: Integer;
begin
    for i := 0 to ac_screen_count() - 1 do
        if screenAt(i, aScreen) and (aScreen.key = aKey) then
            Exit(True);
    Result := False;
end;

{*******************************************************************************
* screenNear
* The display that shows most of aRect; if none does, the one closest to its centre.
*******************************************************************************}
function screenNear(const aRect: TRect): TScreen;
var
    i: Integer;
    common: TRect;
    one: TScreen;
    dx, dy: Int64;
    score, best: Int64;

    function gap(aPoint, aLow, aHigh: Integer): Int64;
    begin
        if aPoint < aLow then
            Result := aLow - aPoint
        else if aPoint > aHigh then
            Result := aPoint - aHigh
        else
            Result := 0;
    end;

begin
    best := Low(Int64);
    FillChar(one, SizeOf(one), 0);
    Result := one;
    for i := 0 to ac_screen_count() - 1 do
    begin
        if not screenAt(i, one) then
            Continue;
        if IntersectRect(common, aRect, one.frame) then
            score := Int64(common.Right - common.Left) * (common.Bottom - common.Top)
        else
        begin
            dx := gap((aRect.Left + aRect.Right) div 2, one.frame.Left, one.frame.Right);
            dy := gap((aRect.Top + aRect.Bottom) div 2, one.frame.Top, one.frame.Bottom);
            score := -(dx * dx + dy * dy) - 1;
        end;
        if score > best then
        begin
            best := score;
            Result := one;
        end;
    end;
end;

{*******************************************************************************
* windowScreen
*******************************************************************************}
function windowScreen(): TScreen;
var
    rect: TRect;
begin
    if screenAt(ac_screen_of_window(), Result) then
        Exit;
    ac_get_rect(rect);
    Result := screenNear(rect);
end;

{*******************************************************************************
* fitted
* aRect, remembered for a display whose work area was aSavedWork, on that display now.
*******************************************************************************}
function fitted(const aRect, aSavedWork, aWork: TRect): TRect;
begin
    if rectsEqual(aSavedWork, aWork) then
        Result := aRect
    else
        Result := remapNormalRect(aRect, aSavedWork, aWork);
    if not fullyWithin(Result, aWork) then
        clampRect(Result, aWork);
end;

{*******************************************************************************
* readNormal
*******************************************************************************}
function readNormal(const aKey: string; out aRect, aWork: TRect; out aZoomed: Boolean): Boolean;
var
    show: Integer;
    text: string;
begin
    Result := False;
    aZoomed := False;
    aWork := mkRect(0, 0, 0, 0);
    if not readValue('mon.' + aKey + '.win', text) then
        Exit;
    if not (nextInt(text, aRect.Left) and nextInt(text, aRect.Top) and nextInt(text, aRect.Right)
            and nextInt(text, aRect.Bottom) and nextInt(text, show)) then
        Exit;
    if (aRect.Right <= aRect.Left) or (aRect.Bottom <= aRect.Top) then
        Exit;
    aZoomed := show = ZOOMED;
    if readValue('mon.' + aKey + '.work', text) then
        parseRect(text, aWork);
    Result := True;
end;

{*******************************************************************************
* remember
* The baseline windowSettled compares with.
*******************************************************************************}
procedure remember();
begin
    ac_get_rect(gLastRect);
    gLastKey := windowScreen().key;
end;

{*******************************************************************************
* saveNormal
*******************************************************************************}
procedure saveNormal();
var
    show: Integer;
    screen: TScreen;
begin
    screen := windowScreen();
    if screen.key = '' then
        Exit;
    show := PLAIN;
    if ac_is_zoomed() <> 0 then
        show := ZOOMED
    else
        ac_get_rect(gPlainRect);
    setStateValues(
        ['mon.' + screen.key + '.win', 'mon.' + screen.key + '.work', 'lastmon'],
        [rectStr(gPlainRect) + ' ' + IntToStr(show), rectStr(screen.work), screen.key]);
end;

{*******************************************************************************
* applyNormal
*******************************************************************************}
procedure applyNormal(const aRect: TRect; aZoomed: Boolean);
begin
    if ac_is_zoomed() <> 0 then
        ac_set_zoomed(0);
    ac_set_rect(aRect);
    gPlainRect := aRect;
    if aZoomed then
        ac_set_zoomed(1);
    remember();
end;

{*******************************************************************************
* applyNormalOn
* The layout remembered for aScreen; without one, the last used layout moved there; without
* any, a centred window.
*******************************************************************************}
procedure applyNormalOn(const aScreen: TScreen);
var
    lastKey: string;
    zoomed: Boolean;
    rect, work: TRect;
begin
    if readNormal(aScreen.key, rect, work, zoomed) then
        applyNormal(fitted(rect, work, aScreen.work), zoomed)
    else if readValue('lastmon', lastKey) and readNormal(Trim(lastKey), rect, work, zoomed) then
        applyNormal(remapNormalRect(rect, work, aScreen.work), zoomed)
    else
        applyNormal(centeredIn(aScreen.work), False);
end;

{*******************************************************************************
* saveKiosk
*******************************************************************************}
procedure saveKiosk();
var
    rect: TRect;
    screen: TScreen;
begin
    screen := windowScreen();
    if screen.key = '' then
        Exit;
    if gKioskFull then
        setStateValues(
            ['mon.' + screen.key + '.kioskfull', 'mon.' + screen.key + '.kioskwork', 'lastmon'],
            ['1', rectStr(screen.work), screen.key])
    else
    begin
        ac_get_rect(rect);
        setStateValues(
            ['mon.' + screen.key + '.kioskfull', 'mon.' + screen.key + '.kioskrect',
             'mon.' + screen.key + '.kioskwork', 'lastmon'],
            ['0', rectStr(rect), rectStr(screen.work), screen.key]);
    end;
end;

{*******************************************************************************
* applyKioskOn
* Fills aScreen, or shows the restored kiosk window there (its remembered rect, else a
* centred 70%).
*******************************************************************************}
procedure applyKioskOn(const aScreen: TScreen; aFull: Boolean);
var
    w, h: Integer;
    text: string;
    rect, work: TRect;
begin
    gKioskFull := aFull;
    if aFull then
    begin
        // Style after the move: the content view asks the display it is on about the notch.
        ac_set_rect(aScreen.frame);
        ac_set_style(AC_STYLE_KIOSK_FULL);
        ac_set_rect(aScreen.frame);
    end
    else
    begin
        ac_set_style(AC_STYLE_KIOSK_RESTORED);
        if readValue('mon.' + aScreen.key + '.kioskrect', text) and parseRect(text, rect) then
        begin
            if not (readValue('mon.' + aScreen.key + '.kioskwork', text)
                    and parseRect(text, work)) then
                work := aScreen.work;
            rect := fitted(rect, work, aScreen.work);
        end
        else
        begin
            w := aScreen.frame.Right - aScreen.frame.Left;
            h := aScreen.frame.Bottom - aScreen.frame.Top;
            rect := mkRect(aScreen.frame.Left + w * 15 div 100, aScreen.frame.Top + h * 15 div 100,
                aScreen.frame.Left + w * 85 div 100, aScreen.frame.Top + h * 85 div 100);
        end;
        ac_set_rect(rect);
    end;
    remember();
end;

{*******************************************************************************
* kioskFullOn
* The kiosk state remembered for the display aKey; fullscreen when there is none.
*******************************************************************************}
function kioskFullOn(const aKey: string): Boolean;
var
    text: string;
begin
    Result := (not readValue('mon.' + aKey + '.kioskfull', text)) or (Trim(text) = '1');
end;

{*******************************************************************************
* loadWindowMode
*******************************************************************************}
function loadWindowMode(out aMode: TWindowMode): Boolean;
var
    text: string;
begin
    Result := readValue('dispmode', text);
    if not Result then
        Exit;
    if LowerCase(Trim(text)) = 'normal' then
        aMode := wmNormal
    else
        aMode := wmKiosk;
end;

{*******************************************************************************
* placeAtStartup
* On the display used last; when it is gone, on the one nearest to the old place.
*******************************************************************************}
procedure placeAtStartup(aMode: TWindowMode);
var
    lastKey: string;
    screen: TScreen;
    zoomed: Boolean;
    rect, work: TRect;
begin
    gMode := aMode;
    if not readValue('lastmon', lastKey) then
        lastKey := '';
    lastKey := Trim(lastKey);
    if not screenByKey(lastKey, screen) then
        if (lastKey <> '') and readNormal(lastKey, rect, work, zoomed) then
            screen := screenNear(rect)
        else
            screen := windowScreen();
    if aMode = wmKiosk then
        applyKioskOn(screen, kioskFullOn(screen.key))
    else
    begin
        applyNormalOn(screen);
        // Zooming works on a visible window only.
        gZoomLater := readNormal(screen.key, rect, work, zoomed) and zoomed;
    end;
end;

{*******************************************************************************
* finishStartup
*******************************************************************************}
procedure finishStartup();
begin
    gShown := True;
    if gZoomLater and (ac_is_zoomed() = 0) then
        ac_set_zoomed(1);
    remember();
end;

{*******************************************************************************
* currentMode
*******************************************************************************}
function currentMode(): TWindowMode;
begin
    Result := gMode;
end;

{*******************************************************************************
* switchMode
*******************************************************************************}
procedure switchMode(aMode: TWindowMode);
var
    screen: TScreen;
begin
    // The system's own full screen has to be left first (its menu item is off meanwhile).
    if (aMode = gMode) or (ac_is_native_fullscreen() <> 0) then
        Exit;
    screen := windowScreen();
    if aMode = wmKiosk then
    begin
        flushWindowState();
        gMode := wmKiosk;
        applyKioskOn(screen, kioskFullOn(screen.key));
        saveKiosk();
        setStateValue('dispmode', 'kiosk');
    end
    else
    begin
        gMode := wmNormal;
        ac_set_style(AC_STYLE_NORMAL);
        applyNormalOn(screen);
        saveNormal();
        setStateValue('dispmode', 'normal');
    end;
end;

{*******************************************************************************
* toggleKioskFull
*******************************************************************************}
procedure toggleKioskFull();
begin
    if gMode <> wmKiosk then
        Exit;
    applyKioskOn(windowScreen(), not gKioskFull);
    saveKiosk();
end;

{*******************************************************************************
* windowSettled
* A pure move to another display takes the layout remembered there; a resize is the user's
* fresh choice and is only written down. A fullscreen kiosk refills the display it is on.
*******************************************************************************}
procedure windowSettled();
var
    rect: TRect;
    moved: Boolean;
    zoomed: Boolean;
    screen: TScreen;
    saved, work: TRect;
begin
    if not gShown then
        Exit;
    screen := windowScreen();
    ac_get_rect(rect);
    if gMode = wmKiosk then
    begin
        if gKioskFull and (not rectsEqual(rect, screen.frame)) then
            applyKioskOn(screen, True);
        remember();
        saveKiosk();
        Exit;
    end;
    moved := (rect.Right - rect.Left = gLastRect.Right - gLastRect.Left)
        and (rect.Bottom - rect.Top = gLastRect.Bottom - gLastRect.Top);
    if moved and (screen.key <> gLastKey) and readNormal(screen.key, saved, work, zoomed) then
        applyNormal(fitted(saved, work, screen.work), zoomed);
    remember();
    saveNormal();
end;

{*******************************************************************************
* displaysChanged
* Not an act of the user, so what is remembered for the displays stays as it was: the window
* is only brought back into view.
*******************************************************************************}
procedure displaysChanged();
var
    rect: TRect;
    screen: TScreen;
begin
    if not gShown then
        Exit;
    ac_get_rect(rect);
    screen := screenNear(rect);
    if gMode = wmKiosk then
    begin
        if gKioskFull then
            applyKioskOn(screen, True);
    end
    else if (ac_is_native_fullscreen() = 0) and (ac_is_zoomed() = 0)
        and (not fullyWithin(rect, screen.work)) then
        applyNormal(remapNormalRect(rect, mkRect(0, 0, 0, 0), screen.work), False);
    remember();
end;

{*******************************************************************************
* flushWindowState
*******************************************************************************}
procedure flushWindowState();
begin
    if gShown and (gMode = wmNormal) and (ac_is_native_fullscreen() = 0) then
        saveNormal();
end;

end.
