/*
 * AppShell - the native side of AppCore on macOS and Linux behind a plain C interface,
 * called from Pascal (UnixShell.pas). It knows the window system and WebKit:
 * darwin/shell/AppShell.m - Cocoa, linux/shell/AppShell.c - GTK. What to do and when is
 * decided in AppMainUnix.pas.
 *
 * Rectangles are global screen coordinates (points, or GTK's scaled pixels) with the origin
 * at the top left of the primary screen and Y growing down, as on Windows, and cover the
 * whole window with its frame. Strings are UTF-8.
 */
#ifndef APPCORE_APPSHELL_H
#define APPCORE_APPSHELL_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    int32_t left, top, right, bottom;
} ACRect;

typedef void (*ACProc)(void);

typedef struct {
    ACProc closeRequested;  /* the user closes the app: ask the page to finish        */
    ACProc closeTick;       /* every ac_start_close_ticks interval while it does      */
    ACProc willTerminate;   /* last call before the process ends                      */
    ACProc settled;         /* a move or resize of the main window has ended          */
    ACProc screensChanged;  /* a display was connected, removed or resized            */
    ACProc toggleMode;      /* menu: Kiosk <-> Normal                                 */
    ACProc toggleFull;      /* kiosk bar: fullscreen <-> restored                     */
} ACCallbacks;

enum { AC_STYLE_NORMAL = 0, AC_STYLE_KIOSK_FULL = 1, AC_STYLE_KIOSK_RESTORED = 2 };

/* --- application (AppShell.m, AppShell.c) --- */
void ac_init(const ACCallbacks *callbacks, const char *title, int english, int devMode);
void ac_set_icon_file(const char *path);
void ac_set_icon_base64(const char *base64);
/* Linux only, for deploy_to.sh: writes the image of an .ico as a .png of that size. 1 = done. */
int ac_icon_to_png(const char *icon, const char *png, int size);
/* Shows an error box on the main thread and ends the process with code 1. Any thread. */
void ac_fail(const char *message);
/* The page has finished (or never will): leave now. Any thread. */
void ac_finish_exit(void);
int ac_is_terminating(void);
void ac_start_close_ticks(int intervalMs);

/* --- main window --- */
void *ac_create_window(void);
void ac_adopt_webview(void *webView);
void ac_show_window(void);
void ac_set_style(int style);
void ac_get_rect(ACRect *rect);
void ac_set_rect(const ACRect *rect);
int ac_is_zoomed(void);
void ac_set_zoomed(int zoomed);
int ac_is_native_fullscreen(void);
int ac_has_page(void);
void ac_open_devtools(void);

/* --- screens --- */
int ac_screen_count(void);
int ac_screen_info(int index, char *key, int keySize, ACRect *frame, ACRect *work);
int ac_screen_of_window(void);

/* --- startup splash; any thread --- */
void ac_splash_start(const char *title);
void ac_splash_title(const char *title);
void ac_splash_phase(const char *phase);
void ac_splash_stop(void);

/* --- processes, ports, clocks (AppProcess.c); any thread --- */
void ac_extend_path(void);
const char *ac_search_path(void);          /* PATH as the children see it             */
int ac_exec_path(char *buffer, int size);
void ac_exec(const char *path, char *const argv[]); /* becomes that program; returns on failure */
/* Runs a shell command in its own process group; the group dies with this process, even
   when this process is killed. logPath may be NULL. Returns the pid, or -1. */
int ac_spawn(const char *workDir, const char *command, const char *logPath);
int ac_wait(int pid);                      /* blocks; exit code, 128+N for a signal   */
int ac_has_exited(int pid, int *exitCode); /* does not block                          */
void ac_kill_trees(const int *pids, int count);
int ac_run(const char *path, const char *arg1, const char *arg2, const char *arg3);
int ac_port_open(int port, int timeoutMs);
uint64_t ac_cpu_idle_ticks(void);

#ifdef __cplusplus
}
#endif

#endif
