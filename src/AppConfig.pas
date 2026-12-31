unit AppConfig;

{$IFDEF FPC}
{$mode delphiunicode}
{$ENDIF}

interface

uses
    SysUtils, Classes;

type
    TAppMode = (amProd, amDev);

    TAppConfig = record
        Mode: TAppMode;
        BunExe: string;          // path to bun.exe (resolved absolute)
        ServerDir: string;       // server project dir (package.json, server.ts)
        UiDir: string;           // UI project dir (quasar)
        ServerPort: Integer;     // backend port
        DevUrl: string;          // URL opened in dev mode (e.g. quasar dev)
        BuildUi: Boolean;        // prod: run `bun run build` before starting
        FullScreen: Boolean;     // open the window borderless fullscreen
        ReadyTimeoutSec: Integer;// max seconds to wait for the port
        ExeAutoUpdate: Boolean;      // self-update the exe/dll at startup
        ExeAutoUpdatePath: string;   // dir holding the newer AppMain.exe / libwebview.dll
        SplashLang: string;          // startup splash language: 'ru' (default) or 'en'
        // Resolved at load time:
        ReadyPort: Integer;      // port to poll before opening the window
        StartUrl: string;        // URL the WebView2 window opens
    end;

{ Loads a KEY=VALUE config file (UTF-8/ANSI, '#' comments). Relative paths are
  resolved against the directory of aPath. Returns False with aError set on
  any fatal problem. }
function loadAppConfig(const aPath: string; out aCfg: TAppConfig; out aError: string): Boolean;

implementation

{*******************************************************************************
* isAbsolutePath
*******************************************************************************}
function isAbsolutePath(const aPath: string): Boolean;
begin
{$IFDEF UNIX}
    Result := (aPath <> '') and (aPath[1] = '/');
{$ELSE}
    Result := ((Length(aPath) >= 2) and (aPath[2] = ':')) or
              ((Length(aPath) >= 2) and (aPath[1] = '\') and (aPath[2] = '\'));
{$ENDIF}
end;

{$IFDEF UNIX}
{*******************************************************************************
* localPath
* One app.cfg serves every platform, so it is written with Windows paths: turns the
* separators around and expands a leading "~/". A path with a drive letter exists only on
* the Windows machine and becomes '' - "not set".
*******************************************************************************}
function localPath(const aPath: string): string;
begin
    if (Length(aPath) >= 2) and (aPath[2] = ':') then
        Exit('');
    Result := StringReplace(aPath, '\', '/', [rfReplaceAll]);
    if Copy(Result, 1, 2) = '~/' then
        Result := string(GetEnvironmentVariable('HOME')) + Copy(Result, 2, Length(Result));
end;
{$ENDIF}

{*******************************************************************************
* resolvePath
*******************************************************************************}
function resolvePath(const aBaseDir, aPath: string): string;
var
    path: string;
begin
{$IFDEF UNIX}
    path := localPath(aPath);
{$ELSE}
    path := aPath;
{$ENDIF}
    if path = '' then
        Exit('');
    if isAbsolutePath(path) then
        Result := path
    else
        Result := ExpandFileName(IncludeTrailingPathDelimiter(aBaseDir) + path);
end;

{*******************************************************************************
* unquote
* Strips one layer of surrounding double or single quotes (config values may be
* written as ExeAutoUpdatePath="c:\path with spaces").
*******************************************************************************}
function unquote(const aValue: string): string;
begin
    Result := aValue;
    if (Length(Result) >= 2)
       and ((Result[1] = '"') or (Result[1] = ''''))
       and (Result[Length(Result)] = Result[1]) then
        Result := Copy(Result, 2, Length(Result) - 2);
end;

{*******************************************************************************
* resolveExe
* Like resolvePath, but a bare command name with no path separator (e.g. 'bun')
* is kept as-is so it is found via PATH instead of being anchored to aBaseDir.
*******************************************************************************}
function resolveExe(const aBaseDir, aValue: string): string;
begin
    if aValue = '' then
        Exit('');
    if (Pos('\', aValue) = 0) and (Pos('/', aValue) = 0) then
        Result := aValue
    else
        Result := resolvePath(aBaseDir, aValue);
{$IFDEF UNIX}
    // "bun.exe" pinned for Windows means the "bun" lying in the same place here; when there
    // is none, the bun of this machine is used.
    if SameText(ExtractFileExt(Result), '.exe') then
        Result := ChangeFileExt(Result, '');
    if (Pos('/', Result) > 0) and (not FileExists(Result)) then
        Result := ExtractFileName(Result);
    if Result = '' then
        Result := 'bun';
{$ENDIF}
end;

{*******************************************************************************
* parseBool
*******************************************************************************}
function parseBool(const aValue: string; aDefault: Boolean): Boolean;
var
    v: string;
begin
    v := LowerCase(Trim(aValue));
    if (v = 'true') or (v = '1') or (v = 'yes') or (v = 'on') then
        Result := True
    else if (v = 'false') or (v = '0') or (v = 'no') or (v = 'off') then
        Result := False
    else
        Result := aDefault;
end;

{*******************************************************************************
* portFromUrl
* Extracts the TCP port from an http(s) URL, e.g. http://localhost:9000/ -> 9000.
* Returns aDefault when no explicit port is present.
*******************************************************************************}
function portFromUrl(const aUrl: string; aDefault: Integer): Integer;
var
    s: string;
    code: Integer;
    portStr: string;
    schemePos, slashPos, colonPos: Integer;
begin
    Result := aDefault;
    s := aUrl;
    schemePos := Pos('://', s);
    if schemePos > 0 then
        Delete(s, 1, schemePos + 2);
    // s is now host[:port][/...]
    slashPos := Pos('/', s);
    if slashPos > 0 then
        s := Copy(s, 1, slashPos - 1);
    colonPos := Pos(':', s);
    if colonPos > 0 then
    begin
        portStr := Copy(s, colonPos + 1, Length(s));
        Val(portStr, Result, code);
        if code <> 0 then
            Result := aDefault;
    end
    else if LowerCase(Copy(aUrl, 1, 6)) = 'https:' then
        Result := 443
    else
        Result := 80;
end;

{$IFDEF UNIX}
const
    OS_SUFFIX = {$IFDEF DARWIN}'.mac'{$ELSE}'.linux'{$ENDIF};

{*******************************************************************************
* hasOwnValue
* True when aLines hold a line for aKey (already lowercase) of this system: "aKey.mac=" or
* "aKey.linux=".
*******************************************************************************}
function hasOwnValue(aLines: TStringList; const aKey: string): Boolean;
var
    i, eqPos: Integer;
    line: string;
begin
    Result := False;
    for i := 0 to aLines.Count - 1 do
    begin
        line := Trim(aLines[i]);
        eqPos := Pos('=', line);
        if (eqPos > 0) and (LowerCase(Trim(Copy(line, 1, eqPos - 1))) = aKey + OS_SUFFIX) then
            Exit(True);
    end;
end;
{$ENDIF}

{*******************************************************************************
* loadAppConfig
*******************************************************************************}
function loadAppConfig(const aPath: string; out aCfg: TAppConfig; out aError: string): Boolean;
var
    i, eqPos: Integer;
    lines: TStringList;
    key, value, line, baseDir: string;
begin
    Result := False;
    aError := '';

    if not FileExists(aPath) then
    begin
        aError := 'Config file not found: ' + aPath;
        Exit;
    end;

    baseDir := ExtractFileDir(ExpandFileName(aPath));

    // Defaults
    aCfg.Mode := amProd;
    aCfg.BunExe := 'bun';
    aCfg.ServerDir := '';
    aCfg.UiDir := '';
    aCfg.ServerPort := 0;
    aCfg.DevUrl := '';
    aCfg.BuildUi := True;
    aCfg.FullScreen := False;
    aCfg.ReadyTimeoutSec := 30;
    aCfg.ExeAutoUpdate := False;
    aCfg.ExeAutoUpdatePath := '';
    aCfg.SplashLang := 'ru';

    lines := TStringList.Create;
    try
        try
            lines.LoadFromFile(aPath);
        except
            on E: Exception do
            begin
                aError := 'Cannot read config: ' + E.Message;
                Exit;
            end;
        end;

        for i := 0 to lines.Count - 1 do
        begin
            line := Trim(lines[i]);
            if (line = '') or (line[1] = '#') or (line[1] = ';') then
                Continue;
            eqPos := Pos('=', line);
            if eqPos <= 0 then
                Continue;
            key := LowerCase(Trim(Copy(line, 1, eqPos - 1)));
            value := Trim(Copy(line, eqPos + 1, Length(line)));
{$IFDEF UNIX}
            // KEY.mac=... replaces KEY=... on macOS and KEY.linux=... on Linux, whichever
            // comes first in the file. The other systems do not know such a key and skip it.
            if Copy(key, Length(key) - Length(OS_SUFFIX) + 1, Length(OS_SUFFIX)) = OS_SUFFIX then
                key := Copy(key, 1, Length(key) - Length(OS_SUFFIX))
            else if hasOwnValue(lines, key) then
                Continue;
{$ENDIF}

            if key = 'mode' then
            begin
                if LowerCase(value) = 'dev' then aCfg.Mode := amDev else aCfg.Mode := amProd;
            end
            else if key = 'bunexe' then aCfg.BunExe := resolveExe(baseDir, value)
            else if key = 'serverdir' then aCfg.ServerDir := resolvePath(baseDir, value)
            else if key = 'uidir' then aCfg.UiDir := resolvePath(baseDir, value)
            else if key = 'serverport' then aCfg.ServerPort := StrToIntDef(value, 0)
            else if key = 'devurl' then aCfg.DevUrl := value
            else if key = 'buildui' then aCfg.BuildUi := parseBool(value, True)
            else if key = 'fullscreen' then aCfg.FullScreen := parseBool(value, False)
            else if key = 'readytimeoutsec' then aCfg.ReadyTimeoutSec := StrToIntDef(value, 30)
            else if key = 'exeautoupdate' then aCfg.ExeAutoUpdate := parseBool(value, False)
            else if key = 'exeautoupdatepath' then aCfg.ExeAutoUpdatePath := resolvePath(baseDir, unquote(value))
            else if key = 'splashlang' then aCfg.SplashLang := LowerCase(value);
        end;
    finally
        FreeAndNil(lines);
    end;

    // Validation
    if aCfg.ServerPort <= 0 then
    begin
        aError := 'ServerPort is missing or invalid in: ' + aPath;
        Exit;
    end;

    // Resolve URL + readiness port
    if aCfg.Mode = amDev then
    begin
        if aCfg.DevUrl = '' then
            aCfg.DevUrl := Format('http://localhost:%d/', [aCfg.ServerPort]);
        aCfg.StartUrl := aCfg.DevUrl;
        aCfg.ReadyPort := portFromUrl(aCfg.DevUrl, aCfg.ServerPort);
    end
    else
    begin
        aCfg.StartUrl := Format('http://localhost:%d/', [aCfg.ServerPort]);
        aCfg.ReadyPort := aCfg.ServerPort;
    end;

    Result := True;
end;

end.
