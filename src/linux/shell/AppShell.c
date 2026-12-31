/* The GTK 3 and WebKitGTK side of AppCore on Linux. See AppShell.h. */
#define _GNU_SOURCE
#include "AppShell.h"

#include <gdk/gdkx.h>
#include <glib-unix.h>
#include <glib/gstdio.h>
#include <gtk/gtk.h>
#include <libsoup/soup.h>
#include <math.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <webkit2/webkit2.h>

enum { BUTTON_WIDTH = 44, BAR_HEIGHT = 30, GRIP = 6 };
enum { SPLASH_WIDTH = 470, SPLASH_HEIGHT = 214, SPLASH_ROWS = 5 };
enum { SETTLE_MS = 250, SCREENS_MS = 300, TOAST_MS = 5000, POPUP_NAME_MS = 500 };
#define DROP_HOOKS "delete window.__appcoreExit; delete window.__appcoreSetWindowMode;"
#define OWN_CHANGE_US (1000 * 1000) /* state events this soon after our own request are its echo */

static const char *const CSS =
    ".ac-stage { background-color: #000; }"
    ".ac-bar { background-color: #ededed; border-radius: 0 0 6px 6px; opacity: 0.24;"
    "          transition: opacity 250ms; }" /* faint, but it can still be found */
    ".ac-bar.ac-hot { opacity: 1; }"
    ".ac-bar button { min-width: 0; min-height: 0; padding: 0; margin: 0; border: none;"
    "                 border-radius: 0; box-shadow: none; background: none; color: #202020; }"
    ".ac-bar button:hover { background-color: #d0d0d0; }"
    ".ac-toast { background-color: rgba(30,30,30,0.92); color: #fff; border-radius: 6px;"
    "            padding: 10px 16px; }"
    ".ac-splash { background-color: #1e1e1e; border-radius: 12px; color: #fff; }"
    ".ac-splash label { color: #fff; font-size: 14px; }"
    ".ac-splash label.ac-title { font-size: 22px; font-weight: bold; }"
    ".ac-splash label.ac-done { color: #999; }";

typedef struct {
    GtkWidget *window;
    WebKitWebView *view;
    char *name;       /* window.name; only a named popup is remembered */
    gboolean shown;
    GdkRectangle at;  /* frame position, content size */
} Popup;

static ACCallbacks gCallbacks;
static char *gTitle, *gId;
static gboolean gEnglish, gDevMode;
static gboolean gTerminating; /* asked the page, waiting for its answer */
static gboolean gPageDone, gLeaving;
static GThread *gMainThread;
static guint gCloseTimer;

static GtkWidget *gWindow, *gStage, *gBar, *gGrips[8];
static WebKitWebView *gPage;
static gboolean gPageLoaded, gErrorPage;
static gint64 gLastCrash;
static GList *gPopups;

static int gStyle = AC_STYLE_NORMAL;
static ACRect gRect = {0, 0, 1024, 768}; /* the last rect asked for or seen */
static gboolean gPending = TRUE;         /* asked for, and the window manager has not settled it */
static gboolean gZoomed, gNativeFull;
static int gRetries;                     /* how often to ask again for a size that did not come */
static gboolean gZoomLater; /* maximize once the plain window has its place */
static gint64 gOwnChange;
static guint gSettleTimer, gScreensTimer;

static GtkWidget *gSplash, *gSplashTitle, *gSplashRows[SPLASH_ROWS];
static GPtrArray *gSplashPhases;
static gboolean gSplashDrawn;

static const char *tr(const char *ru, const char *en) { return gEnglish ? en : ru; }

/* ---------------------------------------------------------------- main thread */

/* Runs fn(data) on the main thread after the current event, in the order of the calls. */
static void later(GSourceFunc fn, gpointer data) { g_idle_add_full(G_PRIORITY_HIGH_IDLE, fn, data, NULL); }

static void onMain(GSourceFunc fn, gpointer data) {
    if (g_thread_self() == gMainThread) {
        fn(data);
    } else {
        later(fn, data);
    }
}

/* ---------------------------------------------------------------- screens */

static GdkDisplay *display(void) { return gdk_display_get_default(); }

static int indexOfMonitor(GdkMonitor *monitor) {
    for (int i = 0; i < gdk_display_get_n_monitors(display()); i++) {
        if (gdk_display_get_monitor(display(), i) == monitor) {
            return i;
        }
    }
    return -1;
}

static GdkMonitor *monitorOfRect(const ACRect *r) {
    return gdk_display_get_monitor_at_point(display(), (r->left + r->right) / 2, (r->top + r->bottom) / 2);
}

static ACRect toAC(const GdkRectangle *r) {
    ACRect out = {r->x, r->y, r->x + r->width, r->y + r->height};
    return out;
}

/* ---------------------------------------------------------------- main window geometry */

/* A rectangle covers the frame the window manager draws, as on the other platforms, while GTK
   sizes the content. The manager says how thick the frame is, usually before the window shows. */
static GtkBorder frameExtents(void) {
    GtkBorder out = {0, 0, 0, 0};
    GdkWindow *window = gtk_widget_get_window(gWindow);
    guchar *data = NULL;
    GdkAtom type;
    int format, length;
    if (gStyle != AC_STYLE_NORMAL || !window || !GDK_IS_X11_WINDOW(window)) {
        return out;
    }
    if (gdk_property_get(window, gdk_atom_intern_static_string("_NET_FRAME_EXTENTS"),
                         gdk_atom_intern_static_string("CARDINAL"), 0, 16, FALSE, &type, &format, &length,
                         &data)) {
        if (format == 32 && length >= (int)(4 * sizeof(long))) {
            const long *edge = (const long *)(void *)data; /* left, right, top, bottom */
            int scale = gdk_window_get_scale_factor(window);
            out.left = (gint16)(edge[0] / scale);
            out.right = (gint16)(edge[1] / scale);
            out.top = (gint16)(edge[2] / scale);
            out.bottom = (gint16)(edge[3] / scale);
        }
        g_free(data);
    }
    return out;
}

static void askFrameExtents(void) {
    GdkWindow *window = gtk_widget_get_window(gWindow);
    if (!window || !GDK_IS_X11_WINDOW(window)) {
        return;
    }
    Display *x = GDK_WINDOW_XDISPLAY(window);
    XEvent event = {0};
    event.xclient.type = ClientMessage;
    event.xclient.window = GDK_WINDOW_XID(window);
    event.xclient.message_type = gdk_x11_get_xatom_by_name("_NET_REQUEST_FRAME_EXTENTS");
    event.xclient.format = 32;
    XSendEvent(x, DefaultRootWindow(x), False, SubstructureNotifyMask | SubstructureRedirectMask, &event);
}

static void applyRect(void) {
    GtkBorder edge = frameExtents();
    int width = gRect.right - gRect.left - edge.left - edge.right;
    int height = gRect.bottom - gRect.top - edge.top - edge.bottom;
    gtk_window_move(GTK_WINDOW(gWindow), gRect.left, gRect.top);
    gtk_window_resize(GTK_WINDOW(gWindow), MAX(1, width), MAX(1, height));
}

static void seeRect(void) {
    GdkWindow *window = gtk_widget_get_window(gWindow);
    GdkRectangle r;
    if (gPending || !window || !gtk_widget_get_visible(gWindow)) {
        return;
    }
    if (gStyle == AC_STYLE_KIOSK_FULL) {
        /* Fullscreen is a state here, not a size: it covers the display whatever is reported. */
        gdk_monitor_get_geometry(gdk_display_get_monitor_at_window(display(), window), &r);
    } else {
        gdk_window_get_frame_extents(window, &r);
    }
    gRect = toAC(&r);
}

static void waitUntilSettled(void);

/* TRUE when the window got another size than asked for: during quick switches of the style the
   thickness of the frame arrives between two requests and the size is off by it. A window
   manager that insists on its own size is asked only a few times. */
static gboolean askAgain(void) {
    GdkRectangle r;
    if (!gPending || gRetries <= 0 || gStyle != AC_STYLE_NORMAL || gZoomed || gLeaving ||
        !gtk_widget_get_visible(gWindow) || gtk_window_is_maximized(GTK_WINDOW(gWindow))) {
        return FALSE;
    }
    gdk_window_get_frame_extents(gtk_widget_get_window(gWindow), &r);
    if (r.width == gRect.right - gRect.left && r.height == gRect.bottom - gRect.top) {
        return FALSE;
    }
    gRetries--;
    applyRect();
    waitUntilSettled();
    return TRUE;
}

static gboolean settle(gpointer data) {
    GdkModifierType buttons = 0;
    GdkDevice *pointer = gdk_seat_get_pointer(gdk_display_get_default_seat(display()));
    gdk_window_get_device_position(gdk_get_default_root_window(), pointer, NULL, NULL, &buttons);
    if (buttons & GDK_BUTTON1_MASK) {
        return G_SOURCE_CONTINUE; /* still being dragged */
    }
    gSettleTimer = 0;
    if (askAgain()) {
        return G_SOURCE_REMOVE;
    }
    gPending = FALSE;
    if (gZoomLater && gtk_widget_get_visible(gWindow)) {
        gZoomLater = FALSE;
        gOwnChange = g_get_monotonic_time();
        gtk_window_maximize(GTK_WINDOW(gWindow)); /* and settle again */
        waitUntilSettled();
        return G_SOURCE_REMOVE;
    }
    if (gtk_widget_get_visible(gWindow) && !gLeaving) {
        if (gStyle == AC_STYLE_NORMAL) {
            gZoomed = gtk_window_is_maximized(GTK_WINDOW(gWindow));
        }
        seeRect();
        if (!gNativeFull) {
            gCallbacks.settled();
        }
    }
    return G_SOURCE_REMOVE;
}

static void waitUntilSettled(void) {
    if (gSettleTimer) {
        g_source_remove(gSettleTimer);
    }
    gSettleTimer = g_timeout_add(SETTLE_MS, settle, NULL);
}

static gboolean onConfigure(GtkWidget *widget, GdkEvent *event, gpointer data) {
    waitUntilSettled();
    return FALSE;
}

static gboolean onProperty(GtkWidget *widget, GdkEventProperty *event, gpointer data) {
    if (event->atom == gdk_atom_intern_static_string("_NET_FRAME_EXTENTS") && gPending &&
        gStyle == AC_STYLE_NORMAL && (!gZoomed || gZoomLater)) {
        applyRect(); /* the frame has got its thickness: the content gives way */
    }
    return FALSE;
}

static gboolean onWindowState(GtkWidget *widget, GdkEventWindowState *event, gpointer data) {
    gboolean echo = g_get_monotonic_time() - gOwnChange < OWN_CHANGE_US;
    if (event->changed_mask & GDK_WINDOW_STATE_FULLSCREEN) {
        gNativeFull = (event->new_window_state & GDK_WINDOW_STATE_FULLSCREEN) && gStyle == AC_STYLE_NORMAL && !echo;
    }
    if ((event->changed_mask & GDK_WINDOW_STATE_MAXIMIZED) && gStyle == AC_STYLE_NORMAL && !echo) {
        gZoomed = (event->new_window_state & GDK_WINDOW_STATE_MAXIMIZED) != 0;
    }
    waitUntilSettled();
    return FALSE;
}

static gboolean screensSettled(gpointer data) {
    gScreensTimer = 0;
    if (!gLeaving) {
        gCallbacks.screensChanged();
    }
    return G_SOURCE_REMOVE;
}

static void onScreens(GdkScreen *screen, gpointer data) {
    if (gScreensTimer) {
        g_source_remove(gScreensTimer);
    }
    gScreensTimer = g_timeout_add(SCREENS_MS, screensSettled, NULL);
}

/* ---------------------------------------------------------------- leaving */

static void savePopup(Popup *popup);

static void leave(int code) {
    if (gLeaving) {
        return;
    }
    if (gWindow) {
        seeRect();
    }
    gLeaving = TRUE;
    for (GList *at = gPopups; at; at = at->next) {
        savePopup(at->data);
    }
    /* Stopping the servers takes a moment; nobody has to look at a dead window meanwhile. */
    for (GList *at = gPopups; at; at = at->next) {
        gtk_widget_hide(((Popup *)at->data)->window);
    }
    if (gWindow) {
        gtk_widget_hide(gWindow);
    }
    gdk_display_flush(display());
    gCallbacks.willTerminate();
    /* Not exit(): it would run the destructors of WebKit and the graphics driver while their
       threads are still at work, and that can wait forever. Everything is on disk by now. */
    fflush(NULL);
    _exit(code);
}

static gboolean leaveNow(gpointer data) {
    gPageDone = TRUE;
    leave(0);
    return G_SOURCE_REMOVE;
}

static gboolean askPage(gpointer data) {
    gCallbacks.closeRequested();
    return G_SOURCE_REMOVE;
}

/* Every way out - the X, Alt+F4, the bar, SIGTERM - ends up here, so the page is always asked
   to write down what it has not written yet. */
static void requestExit(void) {
    if (gPageDone || !ac_has_page()) {
        later(leaveNow, NULL);
    } else if (!gTerminating) {
        gTerminating = TRUE;
        later(askPage, NULL);
    }
}

static gboolean onDelete(GtkWidget *widget, GdkEvent *event, gpointer data) {
    requestExit();
    return TRUE;
}

static gboolean onSignal(gpointer data) {
    requestExit();
    return G_SOURCE_CONTINUE;
}

static gboolean closeTick(gpointer data) {
    gCallbacks.closeTick();
    return G_SOURCE_CONTINUE;
}

void ac_finish_exit(void) { later(leaveNow, NULL); }

int ac_is_terminating(void) { return gTerminating || gPageDone; }

void ac_start_close_ticks(int intervalMs) {
    if (gCloseTimer) {
        g_source_remove(gCloseTimer);
    }
    gCloseTimer = g_timeout_add((guint)intervalMs, closeTick, NULL);
}

static gboolean showFailure(gpointer message) {
    ac_splash_stop();
    GtkWidget *box = gtk_message_dialog_new(NULL, GTK_DIALOG_MODAL, GTK_MESSAGE_ERROR, GTK_BUTTONS_CLOSE, "%s", gTitle);
    gtk_message_dialog_format_secondary_text(GTK_MESSAGE_DIALOG(box), "%s", (char *)message);
    gtk_window_set_title(GTK_WINDOW(box), gTitle);
    gtk_window_set_position(GTK_WINDOW(box), GTK_WIN_POS_CENTER);
    gtk_window_set_keep_above(GTK_WINDOW(box), TRUE);
    gtk_dialog_run(GTK_DIALOG(box));
    leave(1);
    return G_SOURCE_REMOVE;
}

void ac_fail(const char *message) {
    fprintf(stderr, "AppCore: %s\n", message);
    onMain(showFailure, g_strdup(message));
    for (;;) { /* only another thread gets here: the main one ends the process */
        pause();
    }
}

/* ---------------------------------------------------------------- kiosk bar */

typedef enum { ICON_MOVE, ICON_MINIMIZE, ICON_FULL, ICON_DEVTOOLS, ICON_CLOSE } BarIcon;

/* Drawn by hand: an icon theme may lack them, or be missing. */
static gboolean drawIcon(GtkWidget *area, cairo_t *cr, gpointer icon) {
    static const double arrows[4][2] = {{0, -1}, {0, 1}, {-1, 0}, {1, 0}};
    cairo_translate(cr, gtk_widget_get_allocated_width(area) / 2.0, gtk_widget_get_allocated_height(area) / 2.0);
    cairo_set_source_rgb(cr, 0.13, 0.13, 0.13);
    cairo_set_line_width(cr, 1.5);
    switch ((BarIcon)GPOINTER_TO_INT(icon)) {
    case ICON_MOVE:
        for (int i = 0; i < 4; i++) {
            double x = arrows[i][0], y = arrows[i][1];
            cairo_move_to(cr, 0, 0);
            cairo_line_to(cr, 7 * x, 7 * y);
            cairo_move_to(cr, 4.5 * x + 2.5 * y, 4.5 * y + 2.5 * x);
            cairo_line_to(cr, 7 * x, 7 * y);
            cairo_line_to(cr, 4.5 * x - 2.5 * y, 4.5 * y - 2.5 * x);
        }
        break;
    case ICON_MINIMIZE:
        cairo_move_to(cr, -6, 0);
        cairo_line_to(cr, 6, 0);
        break;
    case ICON_FULL:
        cairo_rectangle(cr, -5.5, -5.5, 11, 11);
        break;
    case ICON_DEVTOOLS:
        cairo_move_to(cr, -4, -4.5);
        cairo_line_to(cr, -8.5, 0);
        cairo_line_to(cr, -4, 4.5);
        cairo_move_to(cr, 4, -4.5);
        cairo_line_to(cr, 8.5, 0);
        cairo_line_to(cr, 4, 4.5);
        cairo_move_to(cr, 1.8, -6);
        cairo_line_to(cr, -1.8, 6);
        break;
    case ICON_CLOSE:
        cairo_move_to(cr, -5.5, -5.5);
        cairo_line_to(cr, 5.5, 5.5);
        cairo_move_to(cr, 5.5, -5.5);
        cairo_line_to(cr, -5.5, 5.5);
        break;
    }
    cairo_stroke(cr);
    return FALSE;
}

static void barMinimize(GtkButton *button, gpointer data) { gtk_window_iconify(GTK_WINDOW(gWindow)); }
static void barClose(GtkButton *button, gpointer data) { requestExit(); }
static void barDevTools(GtkButton *button, gpointer data) { ac_open_devtools(); }

static void barFull(GtkButton *button, gpointer data) {
    GdkModifierType keys = 0;
    gtk_get_current_event_state(&keys);
    if (keys & GDK_CONTROL_MASK) {
        gCallbacks.toggleMode();
    } else {
        gCallbacks.toggleFull();
    }
}

/* Dragging the first button moves the window. A fullscreen one the window manager does not let
   go, so it jumps to the display where the button is released. */
static gboolean moveDown(GtkWidget *widget, GdkEventButton *event, gpointer data) {
    if (event->button == 1 && gStyle == AC_STYLE_KIOSK_RESTORED) {
        gtk_window_begin_move_drag(GTK_WINDOW(gWindow), 1, (int)event->x_root, (int)event->y_root, event->time);
    }
    return TRUE;
}

static gboolean moveUp(GtkWidget *widget, GdkEventButton *event, gpointer data) {
    if (event->button == 1 && gStyle == AC_STYLE_KIOSK_FULL) {
        GdkRectangle r;
        gdk_monitor_get_geometry(
            gdk_display_get_monitor_at_point(display(), (int)event->x_root, (int)event->y_root), &r);
        ACRect rect = toAC(&r);
        if (memcmp(&rect, &gRect, sizeof(rect)) != 0) {
            ac_set_rect(&rect);
        }
    }
    return TRUE;
}

static gboolean barHot(GtkWidget *widget, GdkEventCrossing *event, gpointer data) {
    GtkStyleContext *style = gtk_widget_get_style_context(gBar);
    if (event->type == GDK_ENTER_NOTIFY) {
        gtk_style_context_add_class(style, "ac-hot");
    } else if (event->detail != GDK_NOTIFY_INFERIOR) {
        gtk_style_context_remove_class(style, "ac-hot");
    }
    return FALSE;
}

static GtkWidget *barButton(GtkWidget *box, BarIcon icon, const char *tip, GCallback clicked) {
    GtkWidget *button = gtk_button_new(), *area = gtk_drawing_area_new();
    g_signal_connect(area, "draw", G_CALLBACK(drawIcon), GINT_TO_POINTER(icon));
    gtk_container_add(GTK_CONTAINER(button), area);
    gtk_widget_set_size_request(button, BUTTON_WIDTH, BAR_HEIGHT);
    gtk_widget_set_can_focus(button, FALSE); /* the keyboard stays with the page */
    gtk_widget_set_tooltip_text(button, tip);
    if (clicked) {
        g_signal_connect(button, "clicked", clicked, NULL);
    }
    gtk_box_pack_start(GTK_BOX(box), button, FALSE, FALSE, 0);
    return button;
}

/* The bar lies over the page inside the same window, so it moves and hides with it. */
static void createBar(void) {
    GtkWidget *box = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0);
    gBar = gtk_event_box_new();
    gtk_style_context_add_class(gtk_widget_get_style_context(gBar), "ac-bar");
    gtk_container_add(GTK_CONTAINER(gBar), box);
    gtk_widget_set_halign(gBar, GTK_ALIGN_CENTER);
    gtk_widget_set_valign(gBar, GTK_ALIGN_START);
    gtk_widget_add_events(gBar, GDK_ENTER_NOTIFY_MASK | GDK_LEAVE_NOTIFY_MASK);
    g_signal_connect(gBar, "enter-notify-event", G_CALLBACK(barHot), NULL);
    g_signal_connect(gBar, "leave-notify-event", G_CALLBACK(barHot), NULL);

    GtkWidget *move = barButton(box, ICON_MOVE, tr("Переместить", "Move"), NULL);
    g_signal_connect(move, "button-press-event", G_CALLBACK(moveDown), NULL);
    g_signal_connect(move, "button-release-event", G_CALLBACK(moveUp), NULL);
    barButton(box, ICON_MINIMIZE, tr("Свернуть", "Minimize"), G_CALLBACK(barMinimize));
    barButton(box, ICON_FULL,
              tr("Развернуть или восстановить (с Ctrl — обычное окно)",
                 "Fullscreen or restore (with Ctrl: normal window)"),
              G_CALLBACK(barFull));
    if (gDevMode) {
        barButton(box, ICON_DEVTOOLS, tr("Инструменты разработчика", "Developer tools"), G_CALLBACK(barDevTools));
    }
    barButton(box, ICON_CLOSE, tr("Закрыть", "Close"), G_CALLBACK(barClose));
    gtk_widget_show_all(gBar);
    gtk_widget_hide(gBar);
    gtk_overlay_add_overlay(GTK_OVERLAY(gStage), gBar);
}

static gboolean gripDown(GtkWidget *widget, GdkEventButton *event, gpointer edge) {
    if (event->button == 1) {
        gtk_window_begin_resize_drag(GTK_WINDOW(gWindow), (GdkWindowEdge)GPOINTER_TO_INT(edge), 1,
                                     (int)event->x_root, (int)event->y_root, event->time);
    }
    return TRUE;
}

static void gripCursor(GtkWidget *widget, gpointer name) {
    GdkCursor *cursor = gdk_cursor_new_from_name(display(), name);
    gdk_window_set_cursor(gtk_widget_get_window(widget), cursor);
    g_clear_object(&cursor);
}

/* A window without a frame has nothing to take it by for resizing. */
static void createGrips(void) {
    static const struct {
        GdkWindowEdge edge;
        GtkAlign x, y;
        const char *cursor;
    } grips[8] = {
        {GDK_WINDOW_EDGE_NORTH, GTK_ALIGN_FILL, GTK_ALIGN_START, "n-resize"},
        {GDK_WINDOW_EDGE_SOUTH, GTK_ALIGN_FILL, GTK_ALIGN_END, "s-resize"},
        {GDK_WINDOW_EDGE_WEST, GTK_ALIGN_START, GTK_ALIGN_FILL, "w-resize"},
        {GDK_WINDOW_EDGE_EAST, GTK_ALIGN_END, GTK_ALIGN_FILL, "e-resize"},
        {GDK_WINDOW_EDGE_NORTH_WEST, GTK_ALIGN_START, GTK_ALIGN_START, "nw-resize"},
        {GDK_WINDOW_EDGE_NORTH_EAST, GTK_ALIGN_END, GTK_ALIGN_START, "ne-resize"},
        {GDK_WINDOW_EDGE_SOUTH_WEST, GTK_ALIGN_START, GTK_ALIGN_END, "sw-resize"},
        {GDK_WINDOW_EDGE_SOUTH_EAST, GTK_ALIGN_END, GTK_ALIGN_END, "se-resize"},
    };
    for (int i = 0; i < 8; i++) {
        GtkWidget *grip = gtk_event_box_new();
        int size = i < 4 ? GRIP : 2 * GRIP;
        gtk_event_box_set_visible_window(GTK_EVENT_BOX(grip), FALSE);
        gtk_event_box_set_above_child(GTK_EVENT_BOX(grip), TRUE);
        gtk_widget_set_size_request(grip, size, size);
        gtk_widget_set_halign(grip, grips[i].x);
        gtk_widget_set_valign(grip, grips[i].y);
        g_signal_connect(grip, "button-press-event", G_CALLBACK(gripDown), GINT_TO_POINTER(grips[i].edge));
        g_signal_connect(grip, "realize", G_CALLBACK(gripCursor), (gpointer)grips[i].cursor);
        gtk_overlay_add_overlay(GTK_OVERLAY(gStage), grip);
        gGrips[i] = grip;
    }
}

static void updateBar(void) {
    gtk_widget_set_visible(gBar, gStyle != AC_STYLE_NORMAL);
    for (int i = 0; i < 8; i++) {
        gtk_widget_set_visible(gGrips[i], gStyle == AC_STYLE_KIOSK_RESTORED);
    }
}

/* ---------------------------------------------------------------- page */

static void tell(const char *title, const char *text) {
    GtkWidget *box = gtk_message_dialog_new(GTK_WINDOW(gWindow), GTK_DIALOG_MODAL | GTK_DIALOG_DESTROY_WITH_PARENT,
                                            GTK_MESSAGE_WARNING, GTK_BUTTONS_CLOSE, "%s", title);
    gtk_message_dialog_format_secondary_text(GTK_MESSAGE_DIALOG(box), "%s", text);
    g_signal_connect(box, "response", G_CALLBACK(gtk_widget_destroy), NULL);
    gtk_widget_show(box);
}

static gboolean dropWidget(gpointer widget) {
    gtk_widget_destroy(widget);
    g_object_unref(widget);
    return G_SOURCE_REMOVE;
}

/* A line at the bottom of the main window that goes away by itself. */
static void toast(const char *text) {
    GtkWidget *label = gtk_label_new(text);
    gtk_style_context_add_class(gtk_widget_get_style_context(label), "ac-toast");
    gtk_label_set_ellipsize(GTK_LABEL(label), PANGO_ELLIPSIZE_MIDDLE);
    gtk_widget_set_halign(label, GTK_ALIGN_CENTER);
    gtk_widget_set_valign(label, GTK_ALIGN_END);
    gtk_widget_set_margin_bottom(label, 24);
    gtk_overlay_add_overlay(GTK_OVERLAY(gStage), label);
    gtk_overlay_set_overlay_pass_through(GTK_OVERLAY(gStage), label, TRUE);
    gtk_widget_show(label);
    g_timeout_add(TOAST_MS, dropWidget, g_object_ref(label));
}

static WebKitWebView *activePage(void) {
    for (GList *at = gPopups; at; at = at->next) {
        Popup *popup = at->data;
        if (gtk_window_is_active(GTK_WINDOW(popup->window))) {
            return popup->view;
        }
    }
    return gPage;
}

static void onLoad(WebKitWebView *view, WebKitLoadEvent event, gpointer data) {
    if (event == WEBKIT_LOAD_COMMITTED) {
        gPageLoaded = !gErrorPage; /* our own error page has nothing to save */
        gErrorPage = FALSE;
    }
}

/* WebKitGTK shows a page of its own in English; say what happened and offer another try. */
static gboolean onLoadFailed(WebKitWebView *view, WebKitLoadEvent event, char *url, GError *error, gpointer data) {
    if (g_error_matches(error, WEBKIT_NETWORK_ERROR, WEBKIT_NETWORK_ERROR_CANCELLED) ||
        g_error_matches(error, WEBKIT_POLICY_ERROR, WEBKIT_POLICY_ERROR_FRAME_LOAD_INTERRUPTED_BY_POLICY_CHANGE)) {
        return TRUE;
    }
    char *html = g_markup_printf_escaped(
        "<meta charset=utf-8><style>:root{color-scheme:light dark}"
        "body{font:15px sans-serif;text-align:center;margin-top:20vh}</style>"
        "<h2>%s</h2><p>%s</p><p>%s</p><p><a href=\"%s\">%s</a></p>",
        tr("Страница не открылась", "The page did not open"), url, error->message, url, tr("Повторить", "Try again"));
    if (view == gPage) {
        gErrorPage = TRUE;
    }
    webkit_web_view_load_alternate_html(view, html, url, NULL);
    g_free(html);
    return TRUE;
}

static void onCrash(WebKitWebView *view, WebKitWebProcessTerminationReason reason, gpointer data) {
    if (gTerminating) {
        ac_finish_exit(); /* nobody is left to answer */
        return;
    }
    /* Once: a page that crashes again right away must not reload forever. */
    gint64 now = g_get_monotonic_time();
    if (!gLastCrash || now - gLastCrash > 10 * G_USEC_PER_SEC) {
        webkit_web_view_reload(view);
    }
    gLastCrash = now;
}

static gboolean onPolicy(WebKitWebView *view, WebKitPolicyDecision *decision, WebKitPolicyDecisionType type,
                         gpointer data) {
    static const char *const own[] = {"http", "https", "about", "blob", "data", "file", "javascript", "webkit", NULL};
    if (type == WEBKIT_POLICY_DECISION_TYPE_RESPONSE) {
        WebKitResponsePolicyDecision *response = WEBKIT_RESPONSE_POLICY_DECISION(decision);
        SoupMessageHeaders *headers =
            webkit_uri_response_get_http_headers(webkit_response_policy_decision_get_response(response));
        const char *disposition = headers ? soup_message_headers_get_one(headers, "Content-Disposition") : NULL;
        gboolean attachment = disposition && g_ascii_strncasecmp(disposition, "attachment", 10) == 0;
        if (!attachment && webkit_response_policy_decision_is_mime_type_supported(response)) {
            return FALSE;
        }
        webkit_policy_decision_download(decision);
        return TRUE;
    }
    WebKitNavigationAction *action =
        webkit_navigation_policy_decision_get_navigation_action(WEBKIT_NAVIGATION_POLICY_DECISION(decision));
    const char *url = webkit_uri_request_get_uri(webkit_navigation_action_get_request(action));
    char *scheme = url ? g_uri_parse_scheme(url) : NULL;
    gboolean foreign = scheme && !g_strv_contains(own, scheme);
    if (foreign) { /* mailto: and the like */
        gtk_show_uri_on_window(GTK_WINDOW(gWindow), url, GDK_CURRENT_TIME, NULL);
        webkit_policy_decision_ignore(decision);
    }
    g_free(scheme);
    return foreign;
}

/* The local app may use the microphone without a question; any other site gets WebKit's answer,
   which is a refusal. */
static gboolean onPermission(WebKitWebView *view, WebKitPermissionRequest *request, gpointer data) {
    static const char *const local[] = {"localhost", "127.0.0.1", "::1", "[::1]", NULL};
    GUri *uri = g_uri_parse(webkit_web_view_get_uri(view) ? webkit_web_view_get_uri(view) : "", G_URI_FLAGS_NONE, NULL);
    gboolean mine = uri && g_uri_get_host(uri) && g_strv_contains(local, g_uri_get_host(uri));
    g_clear_pointer(&uri, g_uri_unref);
    if (mine && (WEBKIT_IS_USER_MEDIA_PERMISSION_REQUEST(request) ||
                 WEBKIT_IS_DEVICE_INFO_PERMISSION_REQUEST(request))) {
        webkit_permission_request_allow(request);
        return TRUE;
    }
    return FALSE;
}

static void menuToggle(GSimpleAction *action, GVariant *value, gpointer data) { gCallbacks.toggleMode(); }

static gboolean onContextMenu(WebKitWebView *view, WebKitContextMenu *menu, GdkEvent *event,
                              WebKitHitTestResult *hit, gpointer data) {
    static GSimpleAction *toggle;
    if (!toggle) {
        toggle = g_simple_action_new("kiosk", NULL);
        g_signal_connect(toggle, "activate", G_CALLBACK(menuToggle), NULL);
    }
    webkit_context_menu_append(menu, webkit_context_menu_item_new_separator());
    webkit_context_menu_append(
        menu, webkit_context_menu_item_new_from_gaction(
                  G_ACTION(toggle),
                  gStyle == AC_STYLE_NORMAL ? tr("Режим киоска (F11)", "Kiosk mode (F11)")
                                            : tr("Обычное окно (F11)", "Normal window (F11)"),
                  NULL));
    return FALSE;
}

/* The keys a browser has and a bare web view does not. Only those the page has left alone come
   here: WebKit hands them back to the window. */
static gboolean onKey(GtkWidget *window, GdkEventKey *event, gpointer data) {
    guint keys = event->state & gtk_accelerator_get_default_mod_mask();
    WebKitWebView *view = activePage();
    double zoom = webkit_web_view_get_zoom_level(view);
    if (event->keyval == GDK_KEY_F11 && !keys) {
        gCallbacks.toggleMode();
    } else if ((event->keyval == GDK_KEY_F5 && !keys) || (event->keyval == GDK_KEY_r && keys == GDK_CONTROL_MASK)) {
        webkit_web_view_reload(view);
    } else if (gDevMode && event->keyval == GDK_KEY_F12 && !keys) {
        ac_open_devtools();
    } else if (!(keys & GDK_CONTROL_MASK) || (keys & GDK_MOD1_MASK)) {
        return FALSE;
    } else if (event->keyval == GDK_KEY_plus || event->keyval == GDK_KEY_equal || event->keyval == GDK_KEY_KP_Add) {
        webkit_web_view_set_zoom_level(view, MIN(5, zoom * 1.1));
    } else if (event->keyval == GDK_KEY_minus || event->keyval == GDK_KEY_KP_Subtract) {
        webkit_web_view_set_zoom_level(view, MAX(0.25, zoom / 1.1));
    } else if (event->keyval == GDK_KEY_0 || event->keyval == GDK_KEY_KP_0) {
        webkit_web_view_set_zoom_level(view, 1);
    } else if (event->keyval == GDK_KEY_w && window != gWindow) {
        gtk_window_close(GTK_WINDOW(window)); /* never the app itself */
    } else {
        return FALSE;
    }
    return TRUE;
}

/* --- downloads go to the Downloads folder, as in a browser --- */

static gboolean onDestination(WebKitDownload *download, char *suggested, gpointer data) {
    const char *folder = g_get_user_special_dir(G_USER_DIRECTORY_DOWNLOAD);
    char *own = folder ? g_strdup(folder) : g_build_filename(g_get_home_dir(), "Downloads", NULL);
    char *name = g_path_get_basename(suggested && *suggested ? suggested : "download");
    char *dot = strrchr(name, '.');
    char *path = g_build_filename(own, name, NULL);
    g_mkdir_with_parents(own, 0755);
    for (int i = 2; g_file_test(path, G_FILE_TEST_EXISTS); i++) {
        int stem = dot && dot != name ? (int)(dot - name) : (int)strlen(name);
        char *next = g_strdup_printf("%.*s %d%s", stem, name, i, name + stem);
        g_free(path);
        path = g_build_filename(own, next, NULL);
        g_free(next);
    }
    char *uri = g_filename_to_uri(path, NULL, NULL);
    webkit_download_set_destination(download, uri);
    g_object_set_data_full(G_OBJECT(download), "path", path, g_free);
    g_free(uri);
    g_free(name);
    g_free(own);
    return TRUE;
}

static void onDownloadFailed(WebKitDownload *download, GError *error, gpointer data) {
    g_object_set_data(G_OBJECT(download), "failed", GINT_TO_POINTER(1));
    if (!g_error_matches(error, WEBKIT_DOWNLOAD_ERROR, WEBKIT_DOWNLOAD_ERROR_CANCELLED_BY_USER)) {
        tell(tr("Файл не скачался", "The download failed"), error->message);
    }
}

static void onDownloadFinished(WebKitDownload *download, gpointer data) {
    const char *path = g_object_get_data(G_OBJECT(download), "path");
    if (path && !g_object_get_data(G_OBJECT(download), "failed")) {
        char *text = g_strdup_printf("%s %s", tr("Сохранено:", "Saved:"), path);
        toast(text);
        g_free(text);
    }
}

static void onDownload(WebKitWebContext *context, WebKitDownload *download, gpointer data) {
    g_signal_connect(download, "decide-destination", G_CALLBACK(onDestination), NULL);
    g_signal_connect(download, "failed", G_CALLBACK(onDownloadFailed), NULL);
    g_signal_connect(download, "finished", G_CALLBACK(onDownloadFinished), NULL);
}

/* ---------------------------------------------------------------- window.open(): a plain native window */

/* Remembered popups lie next to the program, or in the user's settings when that folder is
   read-only. */
static char *popupsFile(gboolean fallback) {
    char exe[4096];
    if (fallback || !ac_exec_path(exe, sizeof(exe))) {
        char *folder = g_build_filename(g_get_user_config_dir(), gId, NULL);
        g_mkdir_with_parents(folder, 0700);
        char *path = g_build_filename(folder, "AppCore.popups", NULL);
        g_free(folder);
        return path;
    }
    char *folder = g_path_get_dirname(exe);
    char *path = g_build_filename(folder, "AppCore.popups", NULL);
    g_free(folder);
    return path;
}

static GKeyFile *readPopups(void) {
    GKeyFile *file = g_key_file_new();
    for (int fallback = 0; fallback < 2; fallback++) {
        char *path = popupsFile(fallback);
        gboolean ok = g_key_file_load_from_file(file, path, G_KEY_FILE_NONE, NULL);
        g_free(path);
        if (ok) {
            break;
        }
    }
    return file;
}

static void savePopup(Popup *popup) {
    if (!popup->name || !popup->shown) {
        return;
    }
    GKeyFile *file = readPopups();
    int at[4] = {popup->at.x, popup->at.y, popup->at.width, popup->at.height};
    g_key_file_set_integer_list(file, popup->name, "frame", at, 4);
    for (int fallback = 0; fallback < 2; fallback++) {
        char *path = popupsFile(fallback);
        gboolean ok = g_key_file_save_to_file(file, path, NULL);
        g_free(path);
        if (ok) {
            break;
        }
    }
    g_key_file_free(file);
}

/* A window left on a display that is gone would open where nobody can see it. */
static void pullOnScreen(Popup *popup) {
    GdkRectangle area, seen;
    GdkWindow *main = gtk_widget_get_window(gWindow);
    for (int i = 0; i < gdk_display_get_n_monitors(display()); i++) {
        gdk_monitor_get_workarea(gdk_display_get_monitor(display(), i), &area);
        if (gdk_rectangle_intersect(&popup->at, &area, &seen) && seen.width >= 120 && seen.height >= 60) {
            return;
        }
    }
    gdk_monitor_get_workarea(gdk_display_get_monitor_at_window(display(), main), &area);
    popup->at.width = MIN(popup->at.width, area.width);
    popup->at.height = MIN(popup->at.height, area.height);
    popup->at.x = area.x + (area.width - popup->at.width) / 2;
    popup->at.y = area.y + (area.height - popup->at.height) / 2;
}

static void placePopup(Popup *popup) {
    pullOnScreen(popup);
    gtk_window_move(GTK_WINDOW(popup->window), popup->at.x, popup->at.y);
    gtk_window_resize(GTK_WINDOW(popup->window), MAX(1, popup->at.width), MAX(1, popup->at.height));
}

static void showPopup(Popup *popup, const char *name) {
    if (popup->shown) {
        return;
    }
    if (name && *name && *name != '_') {
        gsize count = 0;
        /* The name becomes a group of a key file, where brackets and line ends are not allowed. */
        popup->name = g_uri_escape_string(name, " ", TRUE);
        GKeyFile *file = readPopups();
        int *at = g_key_file_get_integer_list(file, popup->name, "frame", &count, NULL);
        if (at && count == 4 && at[2] > 0 && at[3] > 0) {
            popup->at = (GdkRectangle){at[0], at[1], at[2], at[3]};
        }
        g_free(at);
        g_key_file_free(file);
    }
    popup->shown = TRUE;
    placePopup(popup);
    gtk_window_present(GTK_WINDOW(popup->window));
    gtk_widget_grab_focus(GTK_WIDGET(popup->view));
}

static Popup *popupOf(WebKitWebView *view) {
    for (GList *at = gPopups; at; at = at->next) {
        if (((Popup *)at->data)->view == view) {
            return at->data;
        }
    }
    return NULL;
}

static void onPopupName(GObject *view, GAsyncResult *result, gpointer data) {
    JSCValue *value = webkit_web_view_evaluate_javascript_finish(WEBKIT_WEB_VIEW(view), result, NULL);
    Popup *popup = popupOf(WEBKIT_WEB_VIEW(view)); /* it may be closed already */
    if (popup) {
        char *name = value && jsc_value_is_string(value) ? jsc_value_to_string(value) : NULL;
        showPopup(popup, name);
        g_free(name);
    }
    g_clear_object(&value);
    g_object_unref(view);
}

static gboolean onPopupSilent(gpointer view) {
    Popup *popup = popupOf(view);
    if (popup) {
        showPopup(popup, NULL);
    }
    g_object_unref(view);
    return G_SOURCE_REMOVE;
}

/* A named popup comes back where the user left it. Only the page knows the name. */
static void onPopupReady(WebKitWebView *view, gpointer data) {
    Popup *popup = data;
    GdkRectangle asked, area;
    webkit_window_properties_get_geometry(webkit_web_view_get_window_properties(view), &asked);
    gdk_monitor_get_workarea(gdk_display_get_monitor_at_window(display(), gtk_widget_get_window(gWindow)), &area);
    popup->at.width = asked.width > 0 ? asked.width : 1024;
    popup->at.height = asked.height > 0 ? asked.height : 768;
    gboolean placed = asked.x || asked.y;
    popup->at.x = placed ? asked.x : area.x + (area.width - popup->at.width) / 2;
    popup->at.y = placed ? asked.y : area.y + (area.height - popup->at.height) / 2;
    webkit_web_view_evaluate_javascript(view, "window.name", -1, NULL, NULL, NULL, onPopupName, NULL);
    g_object_ref(view);
    g_timeout_add(POPUP_NAME_MS, onPopupSilent, g_object_ref(view));
}

/* moveTo() and resizeTo(). The main window has modes and a remembered layout: it stays. */
static void onPopupGeometry(WebKitWindowProperties *properties, GParamSpec *spec, gpointer data) {
    Popup *popup = data;
    GdkRectangle asked;
    if (!popup->shown) {
        return;
    }
    webkit_window_properties_get_geometry(properties, &asked);
    if (asked.width > 0 && asked.height > 0) {
        popup->at = asked;
        placePopup(popup);
    }
}

static gboolean onPopupConfigure(GtkWidget *window, GdkEvent *event, gpointer data) {
    Popup *popup = data;
    if (popup->shown && !gtk_window_is_maximized(GTK_WINDOW(window))) {
        gtk_window_get_position(GTK_WINDOW(window), &popup->at.x, &popup->at.y);
        gtk_window_get_size(GTK_WINDOW(window), &popup->at.width, &popup->at.height);
    }
    return FALSE;
}

static void onPopupTitle(WebKitWebView *view, GParamSpec *spec, gpointer window) {
    const char *title = webkit_web_view_get_title(view);
    if (title && *title) {
        gtk_window_set_title(window, title);
    }
}

/* For a page without an opener (a link with target=_blank), see dropHooksInPopups. */
static void onPopupLoad(WebKitWebView *view, WebKitLoadEvent event, gpointer data) {
    if (event == WEBKIT_LOAD_COMMITTED) {
        webkit_web_view_evaluate_javascript(view, DROP_HOOKS, -1, NULL, NULL, NULL, NULL, NULL);
    }
}

static void onPopupClosed(WebKitWebView *view, gpointer window) { gtk_widget_destroy(window); }

static void onPopupGone(GtkWidget *window, gpointer data) {
    Popup *popup = data;
    savePopup(popup);
    gPopups = g_list_remove(gPopups, popup);
    g_signal_handlers_disconnect_by_data(webkit_web_view_get_window_properties(popup->view), popup);
    g_signal_handlers_disconnect_by_data(popup->view, popup);
    g_object_unref(popup->view);
    g_free(popup->name);
    g_free(popup);
}

static void connectPage(WebKitWebView *view);

static GtkWidget *onCreate(WebKitWebView *opener, WebKitNavigationAction *action, gpointer data) {
    Popup *popup = g_new0(Popup, 1);
    popup->view = WEBKIT_WEB_VIEW(webkit_web_view_new_with_related_view(opener));
    g_object_ref_sink(popup->view);
    popup->window = gtk_window_new(GTK_WINDOW_TOPLEVEL);
    gtk_window_set_title(GTK_WINDOW(popup->window), gTitle);
    gtk_container_add(GTK_CONTAINER(popup->window), GTK_WIDGET(popup->view));
    gtk_widget_show(GTK_WIDGET(popup->view));
    gPopups = g_list_append(gPopups, popup);
    connectPage(popup->view);
    g_signal_connect(popup->view, "ready-to-show", G_CALLBACK(onPopupReady), popup);
    g_signal_connect(popup->view, "notify::title", G_CALLBACK(onPopupTitle), popup->window);
    g_signal_connect(popup->view, "load-changed", G_CALLBACK(onPopupLoad), NULL);
    g_signal_connect(popup->view, "close", G_CALLBACK(onPopupClosed), popup->window);
    g_signal_connect(webkit_web_view_get_window_properties(popup->view), "notify::geometry",
                     G_CALLBACK(onPopupGeometry), popup);
    g_signal_connect(popup->window, "configure-event", G_CALLBACK(onPopupConfigure), popup);
    g_signal_connect_after(popup->window, "key-press-event", G_CALLBACK(onKey), NULL);
    g_signal_connect(popup->window, "destroy", G_CALLBACK(onPopupGone), popup);
    return GTK_WIDGET(popup->view);
}

static void connectPage(WebKitWebView *view) {
    g_signal_connect(view, "create", G_CALLBACK(onCreate), NULL);
    g_signal_connect(view, "decide-policy", G_CALLBACK(onPolicy), NULL);
    g_signal_connect(view, "load-failed", G_CALLBACK(onLoadFailed), NULL);
    g_signal_connect(view, "permission-request", G_CALLBACK(onPermission), NULL);
}

/* ---------------------------------------------------------------- application */

void ac_init(const ACCallbacks *callbacks, const char *title, int english, int devMode) {
    gCallbacks = *callbacks;
    gTitle = g_strdup(title);
    gEnglish = english != 0;
    gDevMode = devMode != 0;
    gMainThread = g_thread_self();
    signal(SIGPIPE, SIG_IGN);

    /* One id per deployment keeps the storage of the pages apart, and ties the window to the
       .desktop file written by deploy_to.sh, which computes the same id. */
    char *sum = g_compute_checksum_for_string(G_CHECKSUM_SHA1, title, -1);
    gId = g_strdup_printf("appcore-%.12s", sum);
    g_free(sum);
    g_set_prgname(gId);
    g_set_application_name(gTitle);

    /* Wayland lets no program place its own window, so under it AppCore is an XWayland client. */
    gdk_set_allowed_backends("x11,*");
    if (!gtk_init_check(NULL, NULL)) {
        fprintf(stderr, "AppCore: %s\n", tr("нет графического экрана (DISPLAY)", "no display to open a window on"));
        exit(1);
    }
    gdk_set_program_class(gId);

    GtkCssProvider *css = gtk_css_provider_new();
    gtk_css_provider_load_from_data(css, CSS, -1, NULL);
    gtk_style_context_add_provider_for_screen(gdk_screen_get_default(), GTK_STYLE_PROVIDER(css),
                                              GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
    g_object_unref(css);
    g_signal_connect(gdk_screen_get_default(), "monitors-changed", G_CALLBACK(onScreens), NULL);
    g_signal_connect(gdk_screen_get_default(), "size-changed", G_CALLBACK(onScreens), NULL);
    g_unix_signal_add(SIGTERM, onSignal, NULL);
    g_unix_signal_add(SIGINT, onSignal, NULL);
    g_unix_signal_add(SIGHUP, onSignal, NULL);
}

static guint32 littleEndian(const guchar *at, int bytes) {
    guint32 out = 0;
    while (bytes--) {
        out = out << 8 | at[bytes];
    }
    return out;
}

/* The image of an .ico (or any other image file) for one size: the smallest that is big enough,
   else the biggest. gdk-pixbuf knows no .ico with PNG images inside, and ours are such. */
static GdkPixbuf *iconImage(const guchar *data, gsize size, int wanted) {
    const guchar *best = data;
    gsize bestSize = size;
    int bestWidth = 0;
    if (size > 6 && littleEndian(data, 2) == 0 && littleEndian(data + 2, 2) == 1) {
        guint32 count = littleEndian(data + 4, 2);
        for (guint32 i = 0; i < count && 6 + 16 * (i + 1) <= size; i++) {
            const guchar *entry = data + 6 + 16 * i;
            int width = entry[0] ? entry[0] : 256;
            guint32 length = littleEndian(entry + 8, 4), start = littleEndian(entry + 12, 4);
            if (start > size || length > size - start || length < 8 || memcmp(data + start, "\x89PNG", 4) != 0) {
                continue;
            }
            if (!bestWidth || (width >= wanted ? bestWidth < wanted || width < bestWidth : width > bestWidth)) {
                best = data + start;
                bestSize = length;
                bestWidth = width;
            }
        }
    }
    GdkPixbufLoader *loader = gdk_pixbuf_loader_new();
    gboolean ok = gdk_pixbuf_loader_write(loader, best, bestSize, NULL);
    ok = gdk_pixbuf_loader_close(loader, NULL) && ok;
    GdkPixbuf *image = ok ? gdk_pixbuf_loader_get_pixbuf(loader) : NULL;
    GdkPixbuf *out = image ? gdk_pixbuf_scale_simple(image, wanted, wanted, GDK_INTERP_BILINEAR) : NULL;
    g_object_unref(loader);
    return out;
}

static void setIcon(const guchar *data, gsize size) {
    static const int sizes[] = {16, 24, 32, 48, 64, 128};
    GList *list = NULL;
    for (guint i = 0; i < G_N_ELEMENTS(sizes); i++) {
        GdkPixbuf *image = iconImage(data, size, sizes[i]);
        if (image) {
            list = g_list_append(list, image);
        }
    }
    if (list) {
        gtk_window_set_default_icon_list(list);
    }
    g_list_free_full(list, g_object_unref);
}

void ac_set_icon_file(const char *path) {
    char *data;
    gsize size;
    if (g_file_get_contents(path, &data, &size, NULL)) {
        setIcon((const guchar *)data, size);
        g_free(data);
    }
}

void ac_set_icon_base64(const char *base64) {
    gsize size = 0;
    guchar *data = g_base64_decode(base64, &size);
    setIcon(data, size);
    g_free(data);
}

int ac_icon_to_png(const char *icon, const char *png, int size) {
    char *data;
    gsize length;
    gboolean ok = FALSE;
    if (g_file_get_contents(icon, &data, &length, NULL)) {
        GdkPixbuf *image = iconImage((const guchar *)data, length, size);
        if (image) {
            ok = gdk_pixbuf_save(image, png, "png", NULL, NULL);
            g_object_unref(image);
        }
        g_free(data);
    }
    return ok;
}

/* ---------------------------------------------------------------- main window */

void *ac_create_window(void) {
    gWindow = gtk_window_new(GTK_WINDOW_TOPLEVEL);
    gtk_window_set_title(GTK_WINDOW(gWindow), gTitle);
    gtk_widget_set_size_request(gWindow, 320, 240);
    gStage = gtk_overlay_new();
    gtk_style_context_add_class(gtk_widget_get_style_context(gStage), "ac-stage");
    gtk_container_add(GTK_CONTAINER(gWindow), gStage);
    gtk_widget_show(gStage);
    createGrips();
    createBar(); /* above the grips */
    gtk_widget_add_events(gWindow, GDK_PROPERTY_CHANGE_MASK);
    g_signal_connect(gWindow, "delete-event", G_CALLBACK(onDelete), NULL);
    g_signal_connect(gWindow, "configure-event", G_CALLBACK(onConfigure), NULL);
    g_signal_connect(gWindow, "property-notify-event", G_CALLBACK(onProperty), NULL);
    g_signal_connect(gWindow, "window-state-event", G_CALLBACK(onWindowState), NULL);
    g_signal_connect_after(gWindow, "key-press-event", G_CALLBACK(onKey), NULL);

    GdkRectangle area;
    GdkMonitor *primary = gdk_display_get_primary_monitor(display());
    gdk_monitor_get_workarea(primary ? primary : gdk_display_get_monitor(display(), 0), &area);
    gRect.left = area.x + (area.width - 1024) / 2;
    gRect.top = area.y + (area.height - 768) / 2;
    gRect.right = gRect.left + 1024;
    gRect.bottom = gRect.top + 768;
    gtk_widget_realize(gWindow);
    askFrameExtents();
    return gWindow;
}

void ac_adopt_webview(void *webView) {
    gPage = webView;
    GtkWidget *page = webView;
    WebKitWebContext *context = webkit_web_view_get_context(gPage);
    if (gtk_widget_get_parent(page)) {
        gtk_container_remove(GTK_CONTAINER(gtk_widget_get_parent(page)), page);
    }
    gtk_container_add(GTK_CONTAINER(gStage), page);
    gtk_widget_show(page);
    webkit_settings_set_enable_media_stream(webkit_web_view_get_settings(gPage), TRUE);
    connectPage(gPage);
    g_signal_connect(gPage, "load-changed", G_CALLBACK(onLoad), NULL);
    g_signal_connect(gPage, "web-process-terminated", G_CALLBACK(onCrash), NULL);
    g_signal_connect(gPage, "context-menu", G_CALLBACK(onContextMenu), NULL);
    g_signal_connect(context, "download-started", G_CALLBACK(onDownload), NULL);

    /* Page storage is kept by itself, cookies only when asked. */
    char *folder = g_build_filename(g_get_user_data_dir(), gId, NULL);
    char *cookies = g_build_filename(folder, "cookies.sqlite", NULL);
    g_mkdir_with_parents(folder, 0700);
    webkit_cookie_manager_set_persistent_storage(webkit_web_context_get_cookie_manager(context), cookies,
                                                 WEBKIT_COOKIE_PERSISTENT_STORAGE_SQLITE);
    g_free(cookies);
    g_free(folder);
}

/* A popup is made from the settings of its opener, scripts included, and WebKitGTK does not let
   one replace them. The __appcore* hooks belong to the main page only, so a popup drops them.
   Not in ac_adopt_webview: the library rewrites the list of scripts with every webview_bind. */
static void dropHooksInPopups(void) {
    WebKitUserScript *script = webkit_user_script_new("if (window.opener) {" DROP_HOOKS "}",
                                                      WEBKIT_USER_CONTENT_INJECT_TOP_FRAME,
                                                      WEBKIT_USER_SCRIPT_INJECT_AT_DOCUMENT_START, NULL, NULL);
    webkit_user_content_manager_add_script(webkit_web_view_get_user_content_manager(gPage), script);
    webkit_user_script_unref(script);
}

void ac_show_window(void) {
    dropHooksInPopups();
    updateBar();
    gtk_widget_show(gWindow);
    gtk_window_present(GTK_WINDOW(gWindow));
    gtk_widget_grab_focus(GTK_WIDGET(gPage));
    if (gSplash) {
        gdk_window_raise(gtk_widget_get_window(gSplash));
    }
    gPending = TRUE;
    waitUntilSettled();
}

void ac_set_style(int style) {
    int old = gStyle;
    if (style == old) {
        return;
    }
    if (style != AC_STYLE_NORMAL && gZoomed) {
        gtk_window_unmaximize(GTK_WINDOW(gWindow));
        gZoomed = gZoomLater = FALSE;
    }
    gStyle = style;
    gOwnChange = g_get_monotonic_time();
    gtk_window_set_decorated(GTK_WINDOW(gWindow), style == AC_STYLE_NORMAL);
    if (style == AC_STYLE_KIOSK_FULL) {
        gtk_window_fullscreen_on_monitor(GTK_WINDOW(gWindow), gdk_screen_get_default(),
                                         indexOfMonitor(monitorOfRect(&gRect)));
    } else if (old == AC_STYLE_KIOSK_FULL) {
        gtk_window_unfullscreen(GTK_WINDOW(gWindow));
    }
    updateBar();
    gPending = TRUE;
    waitUntilSettled();
}

void ac_get_rect(ACRect *rect) {
    seeRect();
    *rect = gRect;
}

void ac_set_rect(const ACRect *rect) {
    GdkMonitor *before = monitorOfRect(&gRect);
    gRect = *rect;
    gPending = TRUE;
    gRetries = 3;
    if (gStyle != AC_STYLE_KIOSK_FULL) {
        applyRect();
    } else if (monitorOfRect(&gRect) != before) {
        gOwnChange = g_get_monotonic_time();
        gtk_window_fullscreen_on_monitor(GTK_WINDOW(gWindow), gdk_screen_get_default(),
                                         indexOfMonitor(monitorOfRect(&gRect)));
    }
    waitUntilSettled();
}

int ac_is_zoomed(void) { return gStyle == AC_STYLE_NORMAL && gZoomed; }

void ac_set_zoomed(int zoomed) {
    if (gZoomed == (zoomed != 0)) {
        return;
    }
    gZoomed = zoomed != 0;
    gOwnChange = g_get_monotonic_time();
    if (gZoomed) {
        /* The window manager restores a maximized window to where it was before; for one that
           has not been shown with its frame yet, that place would be off by the frame. */
        gZoomLater = TRUE;
    } else {
        gZoomLater = FALSE;
        gtk_window_unmaximize(GTK_WINDOW(gWindow));
    }
    waitUntilSettled();
}

int ac_is_native_fullscreen(void) { return gNativeFull; }

int ac_has_page(void) { return gPageLoaded; }

void ac_open_devtools(void) { webkit_web_inspector_show(webkit_web_view_get_inspector(activePage())); }

/* ---------------------------------------------------------------- screens */

int ac_screen_count(void) { return gdk_display_get_n_monitors(display()); }

int ac_screen_info(int index, char *key, int keySize, ACRect *frame, ACRect *work) {
    GdkRectangle r;
    GdkMonitor *monitor = gdk_display_get_monitor(display(), index);
    if (!monitor) {
        return 0;
    }
    /* The connector ("HDMI-1"): the one thing known for every display, virtual ones included. */
    const char *model = gdk_monitor_get_model(monitor);
    if (model && *model) {
        snprintf(key, (size_t)keySize, "%s", model);
        g_strcanon(key, G_CSET_A_2_Z G_CSET_a_2_z G_CSET_DIGITS "-", '-');
    } else {
        snprintf(key, (size_t)keySize, "screen-%d", index);
    }
    gdk_monitor_get_geometry(monitor, &r);
    *frame = toAC(&r);
    gdk_monitor_get_workarea(monitor, &r);
    *work = toAC(&r);
    return 1;
}

int ac_screen_of_window(void) {
    seeRect();
    return indexOfMonitor(monitorOfRect(&gRect));
}

/* ---------------------------------------------------------------- splash */

static void drawSplashPhases(void) {
    guint count = gSplashPhases->len, first = count > SPLASH_ROWS ? count - SPLASH_ROWS : 0;
    for (guint row = 0; row < SPLASH_ROWS; row++) {
        GtkStyleContext *style = gtk_widget_get_style_context(gSplashRows[row]);
        guint at = first + row;
        char *text = at < count ? g_strdup_printf("%s  %s", at + 1 == count ? "•" : "✓",
                                                  (char *)gSplashPhases->pdata[at])
                                : g_strdup("");
        gtk_label_set_text(GTK_LABEL(gSplashRows[row]), text);
        g_free(text);
        if (at + 1 < count) {
            gtk_style_context_add_class(style, "ac-done");
        } else {
            gtk_style_context_remove_class(style, "ac-done");
        }
    }
}

static GtkWidget *splashLabel(GtkWidget *box) {
    GtkWidget *label = gtk_label_new("");
    gtk_label_set_xalign(GTK_LABEL(label), 0);
    gtk_label_set_ellipsize(GTK_LABEL(label), PANGO_ELLIPSIZE_END);
    gtk_box_pack_start(GTK_BOX(box), label, FALSE, FALSE, 0);
    return label;
}

static gboolean splashDrawn(GtkWidget *widget, cairo_t *cr, gpointer data) {
    gSplashDrawn = TRUE;
    return FALSE;
}

/* Drawn by hand: GtkSpinner is an SVG icon, and a system without librsvg cannot show it. */
static gboolean drawSpinner(GtkWidget *widget, cairo_t *cr, gpointer data) {
    double turn = 2 * G_PI * (double)(g_get_monotonic_time() % G_USEC_PER_SEC) / G_USEC_PER_SEC;
    cairo_set_source_rgb(cr, 1, 1, 1);
    cairo_set_line_width(cr, 3);
    cairo_set_line_cap(cr, CAIRO_LINE_CAP_ROUND);
    cairo_arc(cr, 16, 16, 12, turn, turn + 1.5 * G_PI);
    cairo_stroke(cr);
    return FALSE;
}

static gboolean spin(GtkWidget *widget, GdkFrameClock *clock, gpointer data) {
    gtk_widget_queue_draw(widget);
    return G_SOURCE_CONTINUE;
}

/* The rounded corners need a transparent window behind them. */
static gboolean clearBehind(GtkWidget *widget, cairo_t *cr, gpointer data) {
    cairo_set_operator(cr, CAIRO_OPERATOR_SOURCE);
    cairo_set_source_rgba(cr, 30 / 255.0, 30 / 255.0, 30 / 255.0, data ? 0 : 1);
    cairo_paint(cr);
    return FALSE;
}

static gboolean splashStart(gpointer title) {
    if (gSplash) {
        g_free(title);
        return G_SOURCE_REMOVE;
    }
    gSplash = gtk_window_new(GTK_WINDOW_TOPLEVEL);
    GdkScreen *screen = gtk_widget_get_screen(gSplash);
    GdkVisual *visual = gdk_screen_is_composited(screen) ? gdk_screen_get_rgba_visual(screen) : NULL;
    if (visual) {
        gtk_widget_set_visual(gSplash, visual);
    }
    gtk_widget_set_app_paintable(gSplash, TRUE);
    g_signal_connect(gSplash, "draw", G_CALLBACK(clearBehind), visual);
    g_signal_connect_after(gSplash, "draw", G_CALLBACK(splashDrawn), NULL);
    gtk_window_set_title(GTK_WINDOW(gSplash), gTitle);
    gtk_window_set_type_hint(GTK_WINDOW(gSplash), GDK_WINDOW_TYPE_HINT_SPLASHSCREEN);
    gtk_window_set_decorated(GTK_WINDOW(gSplash), FALSE);
    gtk_window_set_accept_focus(GTK_WINDOW(gSplash), FALSE);
    gtk_window_set_keep_above(GTK_WINDOW(gSplash), TRUE);
    gtk_window_set_position(GTK_WINDOW(gSplash), GTK_WIN_POS_CENTER);
    gtk_widget_set_size_request(gSplash, SPLASH_WIDTH, SPLASH_HEIGHT);
    gtk_window_set_resizable(GTK_WINDOW(gSplash), FALSE);

    GtkWidget *row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 16), *text = gtk_box_new(GTK_ORIENTATION_VERTICAL, 4);
    GtkWidget *spinner = gtk_drawing_area_new();
    g_signal_connect(spinner, "draw", G_CALLBACK(drawSpinner), NULL);
    gtk_widget_add_tick_callback(spinner, spin, NULL, NULL);
    gtk_style_context_add_class(gtk_widget_get_style_context(row), "ac-splash");
    gtk_widget_set_size_request(spinner, 32, 32);
    gtk_widget_set_valign(spinner, GTK_ALIGN_START);
    gtk_widget_set_margin_start(spinner, 24);
    gtk_widget_set_margin_top(spinner, 24);
    gtk_widget_set_margin_top(text, 24);
    gtk_widget_set_margin_end(text, 24);
    gtk_box_pack_start(GTK_BOX(row), spinner, FALSE, FALSE, 0);
    gtk_box_pack_start(GTK_BOX(row), text, TRUE, TRUE, 0);
    gSplashTitle = splashLabel(text);
    gtk_style_context_add_class(gtk_widget_get_style_context(gSplashTitle), "ac-title");
    gtk_widget_set_margin_bottom(gSplashTitle, 12);
    gtk_label_set_text(GTK_LABEL(gSplashTitle), title);
    g_free(title);
    gSplashPhases = g_ptr_array_new_with_free_func(g_free);
    for (int i = 0; i < SPLASH_ROWS; i++) {
        gSplashRows[i] = splashLabel(text);
    }
    gtk_container_add(GTK_CONTAINER(gSplash), row);
    gtk_widget_show_all(gSplash);

    /* On screen now: the main loop has not started yet. */
    gint64 end = g_get_monotonic_time() + 300 * 1000;
    while (!gSplashDrawn && g_get_monotonic_time() < end) {
        if (!g_main_context_iteration(NULL, FALSE)) {
            g_usleep(2000);
        }
    }
    gdk_display_flush(display());
    return G_SOURCE_REMOVE;
}

static gboolean splashTitle(gpointer title) {
    if (gSplash) {
        gtk_label_set_text(GTK_LABEL(gSplashTitle), title);
    }
    g_free(title);
    return G_SOURCE_REMOVE;
}

static gboolean splashPhase(gpointer phase) {
    if (gSplash) {
        g_ptr_array_add(gSplashPhases, phase);
        drawSplashPhases();
    } else {
        g_free(phase);
    }
    return G_SOURCE_REMOVE;
}

static gboolean splashStop(gpointer data) {
    if (gSplash) {
        gtk_widget_destroy(gSplash);
        g_ptr_array_unref(gSplashPhases);
        gSplash = NULL;
    }
    return G_SOURCE_REMOVE;
}

void ac_splash_start(const char *title) { onMain(splashStart, g_strdup(title)); }
void ac_splash_title(const char *title) { onMain(splashTitle, g_strdup(title)); }
void ac_splash_phase(const char *phase) { onMain(splashPhase, g_strdup(phase)); }
void ac_splash_stop(void) { onMain(splashStop, NULL); }
