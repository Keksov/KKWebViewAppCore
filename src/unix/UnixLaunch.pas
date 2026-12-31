unit UnixLaunch;

{$IFDEF FPC}
{$mode delphiunicode}
{$ENDIF}

{ Starts the backend and frontend and stops them on exit: the counterpart of AppLaunch on
  macOS and Linux. In prod mode there is no console window, so the output goes to a log
  (~/Library/Logs/AppCore, ~/.local/state/AppCore); in dev mode every server gets its own
  terminal window. }

interface

{ Where the output of the step aStep ('build', 'server') goes. }
function logPath(const aStep: string): string;

{ Sets the name the log files start with. }
procedure setLogName(const aName: string);

{ aValue as one word of a shell command. }
function shellQuote(const aValue: string): string;

{ Runs aCommand to the end; False when it could not be started. }
function runAndWait(const aWorkDir, aCommand, aLog: string; out aExitCode: Integer): Boolean;

{ Starts aCommand in the background; False when it could not be started. }
function launchServer(const aWorkDir, aCommand, aLog: string): Boolean;

{ Runs aCommand in a new terminal window that stays open afterwards. }
function launchInTerminal(const aWorkDir, aCommand, aTitle: string): Boolean;

{ Waits until aPort accepts connections on 127.0.0.1 or ::1. False on timeout, and at once
  when the server started by launchServer has already ended (aExitCode is then its code,
  otherwise -1). }
function waitForPort(aPort, aTimeoutSec: Integer; out aExitCode: Integer): Boolean;

{ The first port at or after aStartPort nobody listens on, looking at aMaxTries ports. }
function findFreePort(aStartPort, aMaxTries: Integer): Integer;

{ Stops everything started here, with all child processes. }
procedure terminateProcessGroup();

implementation

uses
    BaseUnix, SysUtils, UnixShell;

const
    PROBE_MS = 150;
{$IFDEF LINUX}
    // There is no one way to say "open a terminal"; $0 is the script to run in it. One that
    // cannot start (it fails, or the script has not left its .pid in 10 s) gives way to the next.
    OPEN_TERMINAL =
        'for t in "x-terminal-emulator -e" "gnome-terminal --" "konsole -e" ' +
        '"xfce4-terminal -x" "xterm -e"; do ' +
        'command -v "${t%% *}" >/dev/null || continue; ' +
        'setsid $t "$0" </dev/null >/dev/null 2>&1 & ' +
        'p=$! i=0; while [ $i -lt 100 ]; do ' +
        '[ -s "${0%.command}.pid" ] && exit 0; ' +
        'if [ "$p" ] && ! kill -0 $p 2>/dev/null; then wait $p || break; p=; fi; ' +
        'sleep 0.1; i=$((i+1)); done; done; exit 1';
{$ENDIF}

var
    gPids: array of Integer;           // background processes
    gLock: TRTLCriticalSection;
    gServer: Integer = 0;              // the prod server, watched by waitForPort
    gStopped: Boolean = False;         // the app is leaving: start nothing any more
    gLogName: string = 'AppCore';
    gPidFiles: array of string;        // one per terminal window

{*******************************************************************************
* logPath
*******************************************************************************}
function logPath(const aStep: string): string;
var
    dir: string;
begin
{$IFDEF DARWIN}
    dir := string(GetEnvironmentVariable('HOME')) + '/Library/Logs/AppCore';
{$ELSE}
    dir := string(GetEnvironmentVariable('XDG_STATE_HOME'));
    if dir = '' then
        dir := string(GetEnvironmentVariable('HOME')) + '/.local/state';
    dir := dir + '/AppCore';
{$ENDIF}
    ForceDirectories(dir);
    Result := dir + '/' + gLogName + '-' + aStep + '.log';
end;

{*******************************************************************************
* setLogName
*******************************************************************************}
procedure setLogName(const aName: string);
begin
    if aName <> '' then
        gLogName := StringReplace(aName, '/', '-', [rfReplaceAll]);
end;

{*******************************************************************************
* shellQuote
*******************************************************************************}
function shellQuote(const aValue: string): string;
begin
    Result := '''' + StringReplace(aValue, '''', '''\''''', [rfReplaceAll]) + '''';
end;

{*******************************************************************************
* start
* Spawns and registers in one step, so an exit in between cannot miss the process.
*******************************************************************************}
function start(const aWorkDir, aCommand, aLog: string): Integer;
begin
    Result := -1;
    EnterCriticalSection(gLock);
    try
        if gStopped then
            Exit;
        Result := ac_spawn(PAnsiChar(utf8(aWorkDir)), PAnsiChar(utf8(aCommand)),
            PAnsiChar(utf8(aLog)));
        if Result > 0 then
        begin
            SetLength(gPids, Length(gPids) + 1);
            gPids[High(gPids)] := Result;
        end;
    finally
        LeaveCriticalSection(gLock);
    end;
end;

{*******************************************************************************
* forget
* A finished process: its number may be given to somebody else.
*******************************************************************************}
procedure forget(aPid: Integer);
var
    i: Integer;
begin
    EnterCriticalSection(gLock);
    try
        for i := 0 to High(gPids) do
            if gPids[i] = aPid then
                gPids[i] := 0;
    finally
        LeaveCriticalSection(gLock);
    end;
end;

{*******************************************************************************
* runAndWait
*******************************************************************************}
function runAndWait(const aWorkDir, aCommand, aLog: string; out aExitCode: Integer): Boolean;
var
    pid: Integer;
begin
    aExitCode := -1;
    pid := start(aWorkDir, aCommand, aLog);
    Result := pid > 0;
    if not Result then
        Exit;
    aExitCode := ac_wait(pid);
    forget(pid);
end;

{*******************************************************************************
* launchServer
*******************************************************************************}
function launchServer(const aWorkDir, aCommand, aLog: string): Boolean;
begin
    gServer := start(aWorkDir, aCommand, aLog);
    Result := gServer > 0;
end;

{*******************************************************************************
* launchInTerminal
* Writes a script and lets the terminal open it: on macOS a .command file needs no
* Automation permission. The shell leaves its process number in a file next to it - that is how the exit finds it.
*******************************************************************************}
function launchInTerminal(const aWorkDir, aCommand, aTitle: string): Boolean;
var
    f: TextFile;
    base: string;
begin
    Result := False;
    base := IncludeTrailingPathDelimiter(string(GetTempDir)) + Format('appcore-%d-%d',
        [Integer(fpGetPid()), Length(gPidFiles)]);
    EnterCriticalSection(gLock);
    try
        if gStopped then
            Exit;
        AssignFile(f, base + '.command');
        try
            Rewrite(f);
            WriteLn(f, '#!/bin/sh');
            WriteLn(f, 'echo $$ > ', utf8(shellQuote(base + '.pid')));
            WriteLn(f, 'printf ''\033]0;%s\007'' ', utf8(shellQuote(aTitle)));
            WriteLn(f, 'export PATH=', utf8(shellQuote(UTF8ToString(RawByteString(ac_search_path())))));
            WriteLn(f, 'cd ', utf8(shellQuote(aWorkDir)), ' && ', utf8(aCommand));
            WriteLn(f, 'exec "${SHELL:-/bin/sh}"');
            CloseFile(f);
        except
            Exit;
        end;
        fpChmod(RawByteString(utf8(base + '.command')), &700);
        SetLength(gPidFiles, Length(gPidFiles) + 1);
        gPidFiles[High(gPidFiles)] := base;
    finally
        LeaveCriticalSection(gLock);
    end;
{$IFDEF DARWIN}
    Result := ac_run('/usr/bin/open', '-a', 'Terminal', PAnsiChar(utf8(base + '.command'))) = 0;
{$ELSE}
    Result := ac_run('/bin/sh', '-c', OPEN_TERMINAL, PAnsiChar(utf8(base + '.command'))) = 0;
{$ENDIF}
end;

{*******************************************************************************
* waitForPort
*******************************************************************************}
function waitForPort(aPort, aTimeoutSec: Integer; out aExitCode: Integer): Boolean;
var
    deadline: QWord;
begin
    Result := False;
    aExitCode := -1;
    deadline := GetTickCount64() + QWord(aTimeoutSec) * 1000;
    repeat
        if ac_port_open(aPort, PROBE_MS) <> 0 then
            Exit(True);
        if gStopped then
            Exit;
        if (gServer > 0) and (ac_has_exited(gServer, aExitCode) <> 0) then
        begin
            forget(gServer);
            Exit;
        end;
        Sleep(200);
    until GetTickCount64() >= deadline;
end;

{*******************************************************************************
* findFreePort
*******************************************************************************}
function findFreePort(aStartPort, aMaxTries: Integer): Integer;
var
    port: Integer;
begin
    for port := aStartPort to aStartPort + aMaxTries - 1 do
        if ac_port_open(port, PROBE_MS) = 0 then
            Exit(port);
    Result := aStartPort;
end;

{*******************************************************************************
* terminateProcessGroup
*******************************************************************************}
procedure terminateProcessGroup();
var
    i: Integer;
    f: TextFile;
    pid: Integer;
    pids: array of Integer;
begin
    EnterCriticalSection(gLock);
    try
        gStopped := True;
        SetLength(pids, 0);
        for i := 0 to High(gPids) do
            if gPids[i] > 0 then
            begin
                SetLength(pids, Length(pids) + 1);
                pids[High(pids)] := gPids[i];
            end;
        for i := 0 to High(gPidFiles) do
        begin
            pid := 0;
            {$I-}
            AssignFile(f, gPidFiles[i] + '.pid');
            Reset(f);
            if IOResult = 0 then
            begin
                ReadLn(f, pid);
                if IOResult <> 0 then
                    pid := 0;
                CloseFile(f);
            end;
            {$I+}
            if pid > 0 then
            begin
                SetLength(pids, Length(pids) + 1);
                pids[High(pids)] := pid;
            end;
            SysUtils.DeleteFile(gPidFiles[i] + '.pid');
            SysUtils.DeleteFile(gPidFiles[i] + '.command');
        end;
        SetLength(gPids, 0);
        SetLength(gPidFiles, 0);
    finally
        LeaveCriticalSection(gLock);
    end;
    if Length(pids) > 0 then
        ac_kill_trees(@pids[0], Length(pids));
end;

initialization
    InitCriticalSection(gLock);

end.
