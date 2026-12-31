unit UnixShell;

{$IFDEF FPC}
{$mode delphiunicode}
{$ENDIF}

{ Records go over as "constref": with "const" FPC follows the C rules and passes small ones
  by value, while the shell expects a pointer.

  Bindings to the native shell of macOS or Linux (shell/AppShell.h, linked in from
  libappshell.a) and the few string helpers every caller needs. The exported names are fixed by linkage. }

interface

uses
    Types;

{$linklib appshell}
{$IFDEF DARWIN}
{$linklib c++}
{$linkframework Cocoa}
{$linkframework QuartzCore}
{$linkframework WebKit}
{$ELSE}
{$linklib stdc++}                      // GTK and WebKitGTK are named by build_app.sh
{$ENDIF}

const
    AC_STYLE_NORMAL         = 0;
    AC_STYLE_KIOSK_FULL     = 1;
    AC_STYLE_KIOSK_RESTORED = 2;

type
    TShellProc = procedure(); cdecl;

    { ACCallbacks, field for field. }
    TShellCallbacks = record
        closeRequested: TShellProc;
        closeTick: TShellProc;
        willTerminate: TShellProc;
        settled: TShellProc;
        screensChanged: TShellProc;
        toggleMode: TShellProc;
        toggleFull: TShellProc;
    end;

procedure ac_init(constref aCallbacks: TShellCallbacks; const aTitle: PAnsiChar;
    aEnglish, aDevMode: Integer); cdecl; external;
procedure ac_set_icon_file(const aPath: PAnsiChar); cdecl; external;
procedure ac_set_icon_base64(const aBase64: PAnsiChar); cdecl; external;
{$IFDEF LINUX}
function ac_icon_to_png(const aIcon, aPng: PAnsiChar; aSize: Integer): Integer; cdecl; external;
{$ENDIF}
procedure ac_fail(const aMessage: PAnsiChar); cdecl; external;
procedure ac_finish_exit(); cdecl; external;
function ac_is_terminating(): Integer; cdecl; external;
procedure ac_start_close_ticks(aIntervalMs: Integer); cdecl; external;

function ac_create_window(): Pointer; cdecl; external;
procedure ac_adopt_webview(aWebView: Pointer); cdecl; external;
procedure ac_show_window(); cdecl; external;
procedure ac_set_style(aStyle: Integer); cdecl; external;
procedure ac_get_rect(out aRect: TRect); cdecl; external;
procedure ac_set_rect(constref aRect: TRect); cdecl; external;
function ac_is_zoomed(): Integer; cdecl; external;
procedure ac_set_zoomed(aZoomed: Integer); cdecl; external;
function ac_is_native_fullscreen(): Integer; cdecl; external;

function ac_screen_count(): Integer; cdecl; external;
function ac_screen_info(aIndex: Integer; aKey: PAnsiChar; aKeySize: Integer;
    out aFrame, aWork: TRect): Integer; cdecl; external;
function ac_screen_of_window(): Integer; cdecl; external;

procedure ac_splash_start(const aTitle: PAnsiChar); cdecl; external;
procedure ac_splash_title(const aTitle: PAnsiChar); cdecl; external;
procedure ac_splash_phase(const aPhase: PAnsiChar); cdecl; external;
procedure ac_splash_stop(); cdecl; external;

procedure ac_extend_path(); cdecl; external;
function ac_search_path(): PAnsiChar; cdecl; external;
function ac_exec_path(aBuffer: PAnsiChar; aSize: Integer): Integer; cdecl; external;
procedure ac_exec(const aPath: PAnsiChar; aArgv: PPAnsiChar); cdecl; external;
function ac_spawn(const aWorkDir, aCommand, aLogPath: PAnsiChar): Integer; cdecl; external;
function ac_wait(aPid: Integer): Integer; cdecl; external;
function ac_has_exited(aPid: Integer; out aExitCode: Integer): Integer; cdecl; external;
procedure ac_kill_trees(aPids: PInteger; aCount: Integer); cdecl; external;
function ac_run(const aPath, aArg1, aArg2, aArg3: PAnsiChar): Integer; cdecl; external;
function ac_port_open(aPort, aTimeoutMs: Integer): Integer; cdecl; external;
function ac_cpu_idle_ticks(): QWord; cdecl; external;

{ UTF-8 for a C call; lives until the end of the calling statement. }
function utf8(const aValue: string): UTF8String;

{ Command-line argument aIndex. The RTL's ParamStr decodes it by the locale, which a program
  started from Finder or a desktop menu may not have. }
function argument(aIndex: Integer): string;

{ Full path of the running program file. }
function programPath(): string;

{ The folder this install lives in: the one holding the .app, or the program file itself
  when it runs outside a bundle. app.cfg, AppCore.ini and AppCore.ico are looked up here. }
function installDir(): string;

{ Path of the .app the program runs from, or '' (always so on Linux). }
function bundlePath(): string;

implementation

uses
    SysUtils;

const
    IN_BUNDLE = '.app/Contents/MacOS/';

{*******************************************************************************
* utf8
*******************************************************************************}
function utf8(const aValue: string): UTF8String;
begin
    Result := UTF8Encode(aValue);
end;

{*******************************************************************************
* argument
*******************************************************************************}
function argument(aIndex: Integer): string;
begin
    if (aIndex < 0) or (aIndex >= argc) then
        Exit('');
    Result := UTF8ToString(RawByteString(argv[aIndex]));
end;

{*******************************************************************************
* programPath
*******************************************************************************}
function programPath(): string;
var
    buffer: array[0..4095] of AnsiChar;
begin
    if ac_exec_path(@buffer[0], SizeOf(buffer)) = 0 then
        Exit(argument(0));
    Result := UTF8ToString(RawByteString(PAnsiChar(@buffer[0])));
end;

{*******************************************************************************
* bundlePath
*******************************************************************************}
function bundlePath(): string;
var
    at: Integer;
    path: string;
begin
    path := programPath();
    at := Pos(IN_BUNDLE, path);
    if at = 0 then
        Result := ''
    else
        Result := Copy(path, 1, at + 3);
end;

{*******************************************************************************
* installDir
*******************************************************************************}
function installDir(): string;
begin
    Result := bundlePath();
    if Result = '' then
        Result := programPath();
    Result := ExtractFilePath(Result);
end;

end.
