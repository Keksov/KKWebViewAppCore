program AppMainUnix;

{$IFDEF FPC}
{$mode delphiunicode}
{$codepage utf8}
{$ENDIF}

{ AppCore for macOS and Linux: the same launcher and window as AppMain.pas on Windows - same app.cfg,
  AppCore.ini, command line and page hooks (window.__appcoreExit, __appcoreRequestExit,
  __appcoreSetWindowMode) - on top of the system's WebKit and a native shell (UnixShell). }

uses
    cthreads, cwstring, Math, SysUtils, Classes, webview, AppConfig, AppRemapTest,
    UnixShell, UnixLaunch, UnixWindowState, PatientDeadline;

const
    SPLASH_LINGER_MS = 700;    // the page paints under the splash before it goes away
    EXIT_TICK_MS     = 500;    // how often the backstop looks at its deadline
    EXIT_WAIT_MS     = 7000;   // a hung page must not keep the window alive forever
    UPDATE_DONE      = 0;      // exit code of the update script: a new version is in place

var
    i: Integer;
    gTitle: string;
    gCfgErr: string;
    gIcon64: string;
    gCfg: TAppConfig;
    gStartUrl: string;
    gDevMode: Boolean;
    gMode: TWindowMode;
    gConfigPath: string;
    gWebView: PWebView;
    gUseServices: Boolean;
    gKioskForced: Boolean;
    gCallbacks: TShellCallbacks;
    gExitDeadline: TPatientDeadline;

{*******************************************************************************
* fail
* From the startup thread too. While the app is leaving, errors are only its echo.
*******************************************************************************}
procedure fail(const aMsg: string);
begin
    if ac_is_terminating() <> 0 then
        while True do
            Sleep(1000);               // the main thread ends the process
    ac_fail(PAnsiChar(utf8(aMsg)));
end;

{*******************************************************************************
* tr
*******************************************************************************}
function tr(const aRu, aEn: string): string;
begin
    if gCfg.SplashLang = 'en' then
        Result := aEn
    else
        Result := aRu;
end;

{*******************************************************************************
* loadBranding
* AppCore.ini next to the program (macOS: next to the .app): AppTitle, and AppIcon (base64) for when there is no
* AppCore.ico.
*******************************************************************************}
procedure loadBranding();
var
    n, eq: Integer;
    line, key: string;
    lines: TStringList;
begin
    gTitle := '';
    gIcon64 := '';
    if not FileExists(installDir() + 'AppCore.ini') then
        Exit;
    lines := TStringList.Create;
    try
        try
            lines.LoadFromFile(installDir() + 'AppCore.ini');
        except
            Exit;
        end;
        for n := 0 to lines.Count - 1 do
        begin
            line := Trim(string(lines[n]));
            if (line <> '') and (line[1] = #$FEFF) then
                Delete(line, 1, 1);
            eq := Pos('=', line);
            if (eq = 0) or (line[1] = '#') or (line[1] = ';') then
                Continue;
            key := LowerCase(Trim(Copy(line, 1, eq - 1)));
            if key = 'apptitle' then
                gTitle := Trim(Copy(line, eq + 1, Length(line)))
            else if key = 'appicon' then
                gIcon64 := Trim(Copy(line, eq + 1, Length(line)));
        end;
    finally
        FreeAndNil(lines);
    end;
end;

{*******************************************************************************
* applyIcon
*******************************************************************************}
procedure applyIcon();
begin
    if FileExists(installDir() + 'AppCore.ico') then
        ac_set_icon_file(PAnsiChar(utf8(installDir() + 'AppCore.ico')))
    else if gIcon64 <> '' then
        ac_set_icon_base64(PAnsiChar(utf8(gIcon64)));
end;

{$IFDEF DARWIN}
{*******************************************************************************
* applySelfUpdate
* ExeAutoUpdatePath.mac names a folder with a newer AppMain.app. The script prepares and
* signs a full copy first and only then swaps, so a failure leaves the old app in place.
* True when the new version has been started and this one must go.
*******************************************************************************}
function applySelfUpdate(const aSourceDir: string): Boolean;
var
    n: Integer;
    source: string;
    command: string;
begin
    Result := False;
    source := IncludeTrailingPathDelimiter(aSourceDir) + 'AppMain.app';
    if (aSourceDir = '') or (bundlePath() = '') or (not DirectoryExists(source)) then
        Exit;
    if ac_run('/bin/sh', PAnsiChar(utf8(bundlePath() + '/Contents/Resources/self-update.sh')),
        PAnsiChar(utf8(source)), PAnsiChar(utf8(bundlePath()))) <> UPDATE_DONE then
        Exit;
    command := 'exec /usr/bin/open -n ' + shellQuote(bundlePath()) + ' --args';
    for n := 1 to argc - 1 do
        command := command + ' ' + shellQuote(argument(n));
    Result := ac_run('/bin/sh', '-c', PAnsiChar(utf8(command)), nil) = 0;
end;
{$ELSE}
{*******************************************************************************
* applySelfUpdate
* ExeAutoUpdatePath.linux names a folder with a newer AppMain. The copy is made aside and
* renamed over the old file, which a running program allows; it gets the time of its source,
* or a source whose clock is ahead would be "newer" at every start. On success this process
* becomes the new version and nothing is returned.
*******************************************************************************}
function applySelfUpdate(const aSourceDir: string): Boolean;
var
    own: string;
    source: string;
begin
    Result := False;
    own := programPath();
    source := IncludeTrailingPathDelimiter(aSourceDir) + 'AppMain';
    if (aSourceDir = '') or (not FileExists(source)) then
        Exit;
    if ac_run('/bin/sh', '-c', PAnsiChar(utf8('n=' + shellQuote(source) + ' o=' + shellQuote(own) +
        '; [ ! "$n" -ef "$o" ] && [ "$n" -nt "$o" ] || exit 1' +
        '; cp "$n" "$o.new" && chmod 755 "$o.new" && touch -r "$n" "$o.new"' +
        ' && mv -f "$o.new" "$o" || { rm -f "$o.new"; exit 1; }')), nil) = UPDATE_DONE then
        ac_exec(PAnsiChar(utf8(own)), argv);
end;
{$ENDIF}

{*******************************************************************************
* resolveFreePorts
* Several AppCore apps can run side by side: each moves to free ports.
*******************************************************************************}
procedure resolveFreePorts();
begin
    gCfg.ServerPort := findFreePort(gCfg.ServerPort, 50);
    if gCfg.Mode = amDev then
        gCfg.ReadyPort := findFreePort(gCfg.ReadyPort, 50)   // the quasar dev server
    else
        gCfg.ReadyPort := gCfg.ServerPort;
    gCfg.StartUrl := Format('http://localhost:%d/', [gCfg.ReadyPort]);
end;

{*******************************************************************************
* startServices
*******************************************************************************}
procedure startServices();
var
    bun: string;
    port: string;
    exitCode: Integer;
begin
    bun := shellQuote(gCfg.BunExe);
    port := Format('PORT=%d ', [gCfg.ServerPort]);
    ac_splash_title(PAnsiChar(utf8(tr('Запуск…', 'Starting'))));
    if gCfg.Mode = amDev then
    begin
        if gCfg.ServerDir <> '' then
        begin
            ac_splash_phase(PAnsiChar(utf8(tr('Запуск сервера', 'Starting backend'))));
            if not launchInTerminal(gCfg.ServerDir, port + bun + ' run dev', 'KK Server (dev)') then
                fail('Failed to open a terminal for the server.');
        end;
        if gCfg.UiDir <> '' then
        begin
            ac_splash_phase(PAnsiChar(utf8(tr('Запуск интерфейса', 'Starting interface'))));
            if not launchInTerminal(gCfg.UiDir,
                Format('%s%s run dev -- --port %d', [port, bun, gCfg.ReadyPort]),
                'KK UI (quasar dev)') then
                fail('Failed to open a terminal for the UI.');
        end;
    end
    else
    begin
        if gCfg.BuildUi and (gCfg.UiDir <> '') then
        begin
            ac_splash_phase(PAnsiChar(utf8(tr('Сборка интерфейса', 'Building interface'))));
            if not runAndWait(gCfg.UiDir, 'exec ' + bun + ' run build', logPath('build'), exitCode) then
                fail('Failed to start UI build (bun run build).');
            if exitCode <> 0 then
                fail(Format('UI build failed (exit code %d).'#10#10'%s', [exitCode, logPath('build')]));
        end;
        if gCfg.ServerDir <> '' then
        begin
            ac_splash_phase(PAnsiChar(utf8(tr('Запуск сервера', 'Starting server'))));
            if not launchServer(gCfg.ServerDir, port + 'exec ' + bun + ' run start',
                logPath('server')) then
                fail('Failed to start the server (bun run start).');
        end;
    end;

    ac_splash_phase(PAnsiChar(utf8(tr('Ожидание готовности', 'Waiting for services'))));
    // Without a console the reason would stay unknown, so a dead server is reported.
    if (not waitForPort(gCfg.ReadyPort, gCfg.ReadyTimeoutSec, exitCode)) and (exitCode >= 0) then
        fail(Format('The server has stopped (exit code %d).'#10#10'%s', [exitCode, logPath('server')]));
    ac_splash_phase(PAnsiChar(utf8(tr('Готово', 'Ready'))));
end;

{*******************************************************************************
* reveal
* GUI thread: shows the window under the splash and opens the page.
*******************************************************************************}
procedure reveal(aWebView: PWebView; aArg: Pointer); cdecl;
begin
    ac_show_window();
    finishStartup();
    webview_navigate(aWebView, PAnsiChar(utf8(gStartUrl)));
end;

{*******************************************************************************
* startupThread
*******************************************************************************}
function startupThread(aParam: Pointer): PtrInt;
begin
    startServices();
    webview_dispatch(gWebView, @reveal, nil);
    Sleep(SPLASH_LINGER_MS);
    ac_splash_stop();
    Result := 0;
end;

{*******************************************************************************
* onCloseRequested
* The page is asked to write down what it has not written yet and answers with
* __appcoreExit(). A page without the hook, or one that throws, leaves at once; one that
* never answers is cut off by the deadline (onCloseTick).
*******************************************************************************}
procedure onCloseRequested(); cdecl;
const
    JS =
        '(function(){try{' +
        'if(window.__appcoreRequestExit){window.__appcoreRequestExit();}' +
        'else{window.__appcoreExit&&window.__appcoreExit();}' +
        '}catch(e){window.__appcoreExit&&window.__appcoreExit();}})()';
begin
    gExitDeadline := TPatientDeadline.Create(EXIT_WAIT_MS);
    ac_start_close_ticks(EXIT_TICK_MS);
    webview_eval(gWebView, PAnsiChar(utf8(JS)));
end;

{*******************************************************************************
* onCloseTick
*******************************************************************************}
procedure onCloseTick(); cdecl;
begin
    if gExitDeadline.Expired() then
        ac_finish_exit();
end;

{*******************************************************************************
* onWillTerminate
*******************************************************************************}
procedure onWillTerminate(); cdecl;
begin
    flushWindowState();
    terminateProcessGroup();
end;

{*******************************************************************************
* onSettled
*******************************************************************************}
procedure onSettled(); cdecl;
begin
    windowSettled();
end;

{*******************************************************************************
* onScreensChanged
*******************************************************************************}
procedure onScreensChanged(); cdecl;
begin
    displaysChanged();
end;

{*******************************************************************************
* onToggleMode
*******************************************************************************}
procedure onToggleMode(); cdecl;
begin
    if currentMode() = wmNormal then
        switchMode(wmKiosk)
    else
        switchMode(wmNormal);
end;

{*******************************************************************************
* onToggleFull
*******************************************************************************}
procedure onToggleFull(); cdecl;
begin
    toggleKioskFull();
end;

{*******************************************************************************
* handleExit - window.__appcoreExit()
*******************************************************************************}
procedure handleExit(const aSeq: PAnsiChar; const aReq: PAnsiChar; aArg: Pointer); cdecl;
begin
    ac_finish_exit();
end;

{*******************************************************************************
* handleSetWindowMode - window.__appcoreSetWindowMode('normal' | 'kiosk' | <toggle>)
*******************************************************************************}
procedure handleSetWindowMode(const aSeq: PAnsiChar; const aReq: PAnsiChar; aArg: Pointer); cdecl;
var
    req: string;
begin
    req := LowerCase(UTF8ToString(RawByteString(aReq)));
    if Pos('normal', req) > 0 then
        switchMode(wmNormal)
    else if Pos('kiosk', req) > 0 then
        switchMode(wmKiosk)
    else
        onToggleMode();
    webview_return(gWebView, aSeq, 0, PAnsiChar('null'));
end;

begin
    // A program started from Finder or a menu may have no locale, and the RTL would fall back to ASCII.
    SetMultiByteConversionCodePage(CP_UTF8);
    SetMultiByteRTLFileSystemCodePage(CP_UTF8);

    gKioskForced := False;
    gStartUrl := 'http://localhost:8080';
    gConfigPath := '';
    for i := 1 to argc - 1 do
        if SameText(argument(i), '--test-remap') then
        begin
            runRemapTest();
            Halt(0);
        end
{$IFDEF LINUX}
        else if SameText(argument(i), '--icon-png') and (i < argc - 2) then
            // deploy_to.sh: the picture of the menu entry
            Halt(1 - ac_icon_to_png(PAnsiChar(utf8(argument(i + 1))), PAnsiChar(utf8(argument(i + 2))), 128))
{$ENDIF}
        else if SameText(argument(i), '-FullScreen') or SameText(argument(i), '--FullScreen') then
            gKioskForced := True
        else if (SameText(argument(i), '-url') or SameText(argument(i), '--url'))
            and (i < argc - 1) then
            gStartUrl := argument(i + 1)
        else if (SameText(argument(i), '-config') or SameText(argument(i), '--config')
            or SameText(argument(i), '-c')) and (i < argc - 1) then
            gConfigPath := argument(i + 1);
    if (gConfigPath = '') and FileExists(installDir() + 'app.cfg') then
        gConfigPath := installDir() + 'app.cfg';

    SetExceptionMask([exInvalidOp, exDenormalized, exZeroDivide,
                      exOverflow, exUnderflow, exPrecision]);
    ac_extend_path();
    loadBranding();

    gCfgErr := '';
    gCfg.SplashLang := 'ru';
    gUseServices := gConfigPath <> '';
    if gUseServices then
        gUseServices := loadAppConfig(gConfigPath, gCfg, gCfgErr);
    gDevMode := gUseServices and (gCfg.Mode = amDev);
    if gUseServices and gCfg.ExeAutoUpdate and applySelfUpdate(gCfg.ExeAutoUpdatePath) then
        Halt(0);

    if gTitle = '' then
        gTitle := 'AppCore';
    setLogName(gTitle);
    gCallbacks.closeRequested := @onCloseRequested;
    gCallbacks.closeTick := @onCloseTick;
    gCallbacks.willTerminate := @onWillTerminate;
    gCallbacks.settled := @onSettled;
    gCallbacks.screensChanged := @onScreensChanged;
    gCallbacks.toggleMode := @onToggleMode;
    gCallbacks.toggleFull := @onToggleFull;
    ac_init(gCallbacks, PAnsiChar(utf8(gTitle)), Ord(gCfg.SplashLang = 'en'), Ord(gDevMode));
    applyIcon();
    if gCfgErr <> '' then
        fail(gCfgErr);

    // -FullScreen, else the mode of the last run, else the config, else a normal window.
    if gKioskForced then
        gMode := wmKiosk
    else if not loadWindowMode(gMode) then
        if gUseServices and gCfg.FullScreen then
            gMode := wmKiosk
        else
            gMode := wmNormal;

    if gUseServices then
    begin
        ac_splash_start(PAnsiChar(utf8(tr('Загрузка…', 'Loading'))));
        resolveFreePorts();
        gStartUrl := gCfg.StartUrl;
    end;

    // The window is ours, so the library does not run or stop the application itself.
    gWebView := webview_create(Ord(gDevMode), ac_create_window());
    if gWebView = nil then
        fail('Failed to create the web view.');
    ac_adopt_webview(webview_get_native_handle(gWebView, Browser_Controller));
    webview_bind(gWebView, '__appcoreExit', @handleExit, nil);
    webview_bind(gWebView, '__appcoreSetWindowMode', @handleSetWindowMode, nil);
    placeAtStartup(gMode);

    if gUseServices then
        BeginThread(@startupThread, nil)
    else
        webview_dispatch(gWebView, @reveal, nil);

    // Does not return: every way out goes through onWillTerminate.
    webview_run(gWebView);
end.
