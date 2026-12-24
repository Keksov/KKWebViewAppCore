unit AppGeometry;

{$IFDEF FPC}
{$mode delphiunicode}
{$ENDIF}

{ Pure window geometry shared by every platform: no window-system calls, so all of it is
  unit-testable (AppRemapTest). Coordinates are screen coordinates with the origin at the
  top left and Y growing down; the macOS shell converts Cocoa's bottom-left origin before
  it gets here. }

interface

uses
    Types;

{ A TRect from its four edges. }
function mkRect(aL, aT, aR, aB: Integer): TRect;

function rectsEqual(const aA, aB: TRect): Boolean;
function fullyWithin(const aInner, aOuter: TRect): Boolean;
procedure clampRect(var aRect: TRect; const aWork: TRect);

{ A centred 1024x768 (clamped) rectangle inside aWork. }
function centeredIn(const aWork: TRect): TRect;

{ Remaps a saved Normal window rect onto the target monitor's work area when the display
  config changed (e.g. the monitor is gone / a different resolution). Pure geometry, so it
  is unit-testable. aSavedMon is the work area of the monitor the window was on (an empty
  rect means unknown). Policy: target >= source -> preserve the edge margins (window grows,
  so a near-maximized window stays near-maximized on a bigger screen); target < source ->
  keep the size if it still fits, else fill the target work area. Maximized/fullscreen state
  is applied by the caller on top of the returned rect. }
function remapNormalRect(const aSavedWin, aSavedMon, aTargetWork: TRect): TRect;

implementation

uses
    Math;

const
    MIN_W = 320;                           // never restore a window smaller than this
    MIN_H = 240;

{*******************************************************************************
* mkRect
*******************************************************************************}
function mkRect(aL, aT, aR, aB: Integer): TRect;
begin
    Result.Left := aL;
    Result.Top := aT;
    Result.Right := aR;
    Result.Bottom := aB;
end;

{*******************************************************************************
* rectsEqual
*******************************************************************************}
function rectsEqual(const aA, aB: TRect): Boolean;
begin
    Result := (aA.Left = aB.Left) and (aA.Top = aB.Top)
        and (aA.Right = aB.Right) and (aA.Bottom = aB.Bottom);
end;

{*******************************************************************************
* fullyWithin — True when aInner lies entirely inside aOuter.
*******************************************************************************}
function fullyWithin(const aInner, aOuter: TRect): Boolean;
begin
    Result := (aInner.Left >= aOuter.Left) and (aInner.Top >= aOuter.Top)
        and (aInner.Right <= aOuter.Right) and (aInner.Bottom <= aOuter.Bottom);
end;

{*******************************************************************************
* clampRect — fits aRect inside aWork: cap the size to the work area (min MIN_W/H) and
* shift it fully on-screen.
*******************************************************************************}
procedure clampRect(var aRect: TRect; const aWork: TRect);
var
    w, h, workW, workH: Integer;
begin
    workW := aWork.Right - aWork.Left;
    workH := aWork.Bottom - aWork.Top;
    w := Min(Max(aRect.Right - aRect.Left, Min(MIN_W, workW)), workW);
    h := Min(Max(aRect.Bottom - aRect.Top, Min(MIN_H, workH)), workH);
    if aRect.Left + w > aWork.Right then
        aRect.Left := aWork.Right - w;
    if aRect.Top + h > aWork.Bottom then
        aRect.Top := aWork.Bottom - h;
    if aRect.Left < aWork.Left then
        aRect.Left := aWork.Left;
    if aRect.Top < aWork.Top then
        aRect.Top := aWork.Top;
    aRect.Right := aRect.Left + w;
    aRect.Bottom := aRect.Top + h;
end;

{*******************************************************************************
* remapNormalRect — see the interface comment. Pure geometry.
*******************************************************************************}
function remapNormalRect(const aSavedWin, aSavedMon, aTargetWork: TRect): TRect;
var
    r: TRect;
    hasSrc: Boolean;
    winW, winH, tW, tH, sW, sH: Integer;
begin
    winW := aSavedWin.Right - aSavedWin.Left;
    winH := aSavedWin.Bottom - aSavedWin.Top;
    tW := aTargetWork.Right - aTargetWork.Left;
    tH := aTargetWork.Bottom - aTargetWork.Top;
    sW := aSavedMon.Right - aSavedMon.Left;
    sH := aSavedMon.Bottom - aSavedMon.Top;
    hasSrc := (sW > 0) and (sH > 0);

    if hasSrc and (tW >= sW) and (tH >= sH) then
    begin
        // Target monitor >= source: preserve the distance to each edge (the window grows,
        // so a near-maximized window stays near-maximized on a bigger screen).
        r.Left := aTargetWork.Left + Max(0, aSavedWin.Left - aSavedMon.Left);
        r.Top := aTargetWork.Top + Max(0, aSavedWin.Top - aSavedMon.Top);
        r.Right := aTargetWork.Right - Max(0, aSavedMon.Right - aSavedWin.Right);
        r.Bottom := aTargetWork.Bottom - Max(0, aSavedMon.Bottom - aSavedWin.Bottom);
    end
    else if (winW <= tW) and (winH <= tH) then
    begin
        // Smaller (or unknown) target, window still fits: keep the size. Preserve the
        // relative top-left offset when the source is known, else centre it.
        if hasSrc then
        begin
            r.Left := aTargetWork.Left + Round((aSavedWin.Left - aSavedMon.Left) / sW * tW);
            r.Top := aTargetWork.Top + Round((aSavedWin.Top - aSavedMon.Top) / sH * tH);
        end
        else
        begin
            r.Left := aTargetWork.Left + (tW - winW) div 2;
            r.Top := aTargetWork.Top + (tH - winH) div 2;
        end;
        r.Right := r.Left + winW;
        r.Bottom := r.Top + winH;
    end
    else
        // Window does not fit the smaller target: fill its work area (stay Normal).
        r := aTargetWork;

    clampRect(r, aTargetWork);
    Result := r;
end;

{*******************************************************************************
* centeredIn — a centred 1024x768 (clamped) rectangle inside aWork.
*******************************************************************************}
function centeredIn(const aWork: TRect): TRect;
begin
    Result.Left := aWork.Left + Max(0, (aWork.Right - aWork.Left - 1024) div 2);
    Result.Top := aWork.Top + Max(0, (aWork.Bottom - aWork.Top - 768) div 2);
    Result.Right := Result.Left + 1024;
    Result.Bottom := Result.Top + 768;
    clampRect(Result, aWork);
end;

end.
