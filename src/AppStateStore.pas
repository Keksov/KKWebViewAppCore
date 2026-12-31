unit AppStateStore;

{$IFDEF FPC}
{$mode delphiunicode}
{$ENDIF}

{ The key=value state file that remembers the window layout across runs. AppWindowState
  (Windows) and UnixWindowState (macOS, Linux) describe the keys; this unit only reads and writes. }

interface

uses
    Types;

function readValue(const aKey: string; out aValue: string): Boolean;
procedure setStateValues(const aKeys, aValues: array of string);
procedure setStateValue(const aKey, aValue: string);

function nextInt(var aStr: string; out aVal: Integer): Boolean;
function parseRect(const aStr: string; out aRect: TRect): Boolean;
function rectStr(const aRect: TRect): string;

implementation

uses
    SysUtils, AppGeometry;

const
    STATE_NAME = 'AppCore.window';

{*******************************************************************************
* exePathKey — FNV-1a hash (hex) of the lowercased full exe path; the per-install
* key for the temp-dir fallback file.
*******************************************************************************}
function exePathKey(): string;
var
    i: Integer;
    h: LongWord;
    p: UnicodeString;
begin
    p := LowerCase(UnicodeString(ParamStr(0)));
    h := LongWord(2166136261);
    for i := 1 to Length(p) do
    begin
        h := h xor LongWord(Ord(p[i]));
        h := h * LongWord(16777619);
    end;
    Result := IntToHex(h, 8);
end;

{*******************************************************************************
* nearExePath / tempPath — the two candidate state-file locations.
*******************************************************************************}
{$IFDEF DARWIN}
// A signed .app must not be written to, and the folder around it is often a git working
// copy, so macOS keeps the state where the system wants it - one file per install.
function nearExePath(): string;
var
    dir: string;
begin
    dir := string(GetEnvironmentVariable('HOME')) + '/Library/Application Support/AppCore';
    ForceDirectories(dir);
    Result := dir + '/' + exePathKey + '-' + STATE_NAME;
end;
{$ELSE}
function nearExePath(): string;
begin
    Result := ExtractFilePath(ParamStr(0)) + STATE_NAME;
end;
{$ENDIF}

{$IFDEF LINUX}
// /tmp is emptied by a restart, so a read-only install keeps its state in the home folder.
function tempPath(): string;
var
    dir: string;
begin
    dir := string(GetEnvironmentVariable('XDG_STATE_HOME'));
    if dir = '' then
        dir := string(GetEnvironmentVariable('HOME')) + '/.local/state';
    dir := dir + '/AppCore';
    ForceDirectories(dir);
    Result := dir + '/' + exePathKey + '-' + STATE_NAME;
end;
{$ELSE}
function tempPath(): string;
begin
    Result := IncludeTrailingPathDelimiter(GetTempDir) + 'AppCore-' + exePathKey + '.window';
end;
{$ENDIF}

{*******************************************************************************
* writeStateFile — writes aData next to the exe, else to the temp fallback.
*******************************************************************************}
procedure writeStateFile(const aData: string);

    function tryWrite(const aPath: string): Boolean;
    var
        f: TextFile;
    begin
        Result := False;
        try
            AssignFile(f, aPath);
            Rewrite(f);
            try
                Write(f, aData);
            finally
                CloseFile(f);
            end;
            Result := True;
        except
            Result := False;
        end;
    end;

begin
    if not tryWrite(nearExePath) then
        tryWrite(tempPath);
end;

{*******************************************************************************
* readStateFile — reads the whole state file (near-exe preferred, then temp).
*******************************************************************************}
function readStateFile(out aData: string): Boolean;

    function tryRead(const aPath: string): Boolean;
    var
        f: TextFile;
        line: string;
    begin
        Result := False;
        if not FileExists(aPath) then
            Exit;
        try
            AssignFile(f, aPath);
            Reset(f);
            try
                while not Eof(f) do
                begin
                    ReadLn(f, line);
                    aData := aData + line + #10;
                end;
            finally
                CloseFile(f);
            end;
            Result := True;
        except
            Result := False;
        end;
    end;

begin
    aData := '';
    Result := tryRead(nearExePath) or tryRead(tempPath);
end;

{*******************************************************************************
* readValue — returns the value of "aKey=..." from the state file.
*******************************************************************************}
function readValue(const aKey: string; out aValue: string): Boolean;
var
    nl: Integer;
    data: string;
    rest: string;
    line: string;
    prefix: string;
begin
    Result := False;
    aValue := '';
    if not readStateFile(data) then
        Exit;
    prefix := aKey + '=';
    rest := data;
    while rest <> '' do
    begin
        nl := Pos(#10, rest);
        if nl > 0 then
        begin
            line := Copy(rest, 1, nl - 1);
            rest := Copy(rest, nl + 1, Length(rest));
        end
        else
        begin
            line := rest;
            rest := '';
        end;
        line := Trim(line);
        if Copy(line, 1, Length(prefix)) = prefix then
        begin
            aValue := Copy(line, Length(prefix) + 1, Length(line));
            Exit(True);
        end;
    end;
end;

{*******************************************************************************
* setStateValues — updates several "key=value" pairs in ONE read-modify-write pass,
* preserving all other keys (a settle event updates three keys; one file rewrite).
*******************************************************************************}
procedure setStateValues(const aKeys, aValues: array of string);
var
    data: string;
    rest: string;
    line: string;
    keep: Boolean;
    i, nl: Integer;
    outData: string;
begin
    outData := '';
    if readStateFile(data) then
    begin
        rest := data;
        while rest <> '' do
        begin
            nl := Pos(#10, rest);
            if nl > 0 then
            begin
                line := Trim(Copy(rest, 1, nl - 1));
                rest := Copy(rest, nl + 1, Length(rest));
            end
            else
            begin
                line := Trim(rest);
                rest := '';
            end;
            if line = '' then
                Continue;
            keep := True;
            for i := Low(aKeys) to High(aKeys) do
                if Copy(line, 1, Length(aKeys[i]) + 1) = aKeys[i] + '=' then
                begin
                    keep := False;
                    Break;
                end;
            if keep then
                outData := outData + line + #13#10;
        end;
    end;
    for i := Low(aKeys) to High(aKeys) do
        outData := outData + aKeys[i] + '=' + aValues[i] + #13#10;
    writeStateFile(outData);
end;

{*******************************************************************************
* setStateValue — single-key form of setStateValues.
*******************************************************************************}
procedure setStateValue(const aKey, aValue: string);
begin
    setStateValues([aKey], [aValue]);
end;

{*******************************************************************************
* nextInt — pops the next space-separated integer token from aStr.
*******************************************************************************}
function nextInt(var aStr: string; out aVal: Integer): Boolean;
var
    sp: Integer;
    tok: string;
begin
    aStr := TrimLeft(aStr);
    sp := Pos(' ', aStr);
    if sp > 0 then
    begin
        tok := Copy(aStr, 1, sp - 1);
        aStr := Copy(aStr, sp + 1, Length(aStr));
    end
    else
    begin
        tok := aStr;
        aStr := '';
    end;
    Result := TryStrToInt(tok, aVal);
end;

{*******************************************************************************
* parseRect — parses "l t r b" into aRect. False when malformed.
*******************************************************************************}
function parseRect(const aStr: string; out aRect: TRect): Boolean;
var
    s: string;
    l, t, r, b: Integer;
begin
    s := Trim(aStr);
    Result := nextInt(s, l) and nextInt(s, t) and nextInt(s, r) and nextInt(s, b);
    if Result then
        aRect := mkRect(l, t, r, b);
end;

{*******************************************************************************
* rectStr — "l t r b" for aRect.
*******************************************************************************}
function rectStr(const aRect: TRect): string;
begin
    Result := Format('%d %d %d %d', [aRect.Left, aRect.Top, aRect.Right, aRect.Bottom]);
end;

end.
