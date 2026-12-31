unit PatientDeadline;

{$IFDEF FPC}
{$mode delphiunicode}
{$ENDIF}

{ Counterpart, for macOS and Linux, of KKMindWave/SharedPasCore/PatientDeadline.pas, which reads the Windows
  kernel. Same rule for a wait that is not for a process: a stretch does not count when no
  core was idle during it, or when the one who waits was itself stopped (more than two steps
  between questions). If the counters cannot be read, it is an ordinary clock. }

interface

const
    PATIENT_TICK_MS = 1000;

type
    TPatientDeadline = class
private
    FtimeoutMs              : QWord;
    FcountedMs              : QWord;
    FtickAt                 : QWord;
    FidleTicks              : QWord;

public
    constructor Create(aTimeoutMs: QWord);
    function    Expired(): Boolean;
    end;

implementation

uses
    SysUtils, UnixShell;

{*******************************************************************************
* Create
*******************************************************************************}
constructor TPatientDeadline.Create(aTimeoutMs: QWord);
begin
    inherited Create;
    FtimeoutMs := aTimeoutMs;
    FcountedMs := 0;
    FtickAt := GetTickCount64();
    FidleTicks := ac_cpu_idle_ticks();
end;

{*******************************************************************************
* Expired
*******************************************************************************}
function TPatientDeadline.Expired(): Boolean;
var
    starved: Boolean;
    idleTicks: QWord;
    elapsedMs: QWord;
begin
    elapsedMs := GetTickCount64() - FtickAt;
    if (elapsedMs < PATIENT_TICK_MS) and (FcountedMs + elapsedMs < FtimeoutMs) then
        Exit(False);
    idleTicks := ac_cpu_idle_ticks();
    starved := (idleTicks > 0) and (idleTicks = FidleTicks);
    FidleTicks := idleTicks;
    if (not starved) and (elapsedMs <= 2 * PATIENT_TICK_MS) then
        Inc(FcountedMs, elapsedMs);
    FtickAt := GetTickCount64();
    Result := FcountedMs >= FtimeoutMs;
end;

end.
