#include "my_application.h"

#include <flutter_linux/flutter_linux.h>
#ifdef GDK_WINDOWING_X11
#include <gdk/gdkx.h>
#endif

#include "flutter/generated_plugin_registrant.h"

struct PendingQuick {
  FlValue* request;
  FlMethodCall* caller;
};

struct _MyApplication {
  GtkApplication parent_instance;
  GtkWindow* main_window;
  GtkWindow* quick_window;
  FlValue* quick_request;
  FlMethodCall* open_call;
  GQueue pending_quick;
  gboolean busy;
  gboolean saved;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

// Called when first Flutter frame received.
static void first_frame_cb(FlView* view, gpointer) {
  auto* window = GTK_WINDOW(gtk_widget_get_toplevel(GTK_WIDGET(view)));
  gtk_window_present(window);
}

static GtkWindow* create_window(MyApplication* self, gchar** args, gboolean quick);

static void respond(FlMethodCall* call, FlValue* value) {
  g_autoptr(FlMethodResponse) response = FL_METHOD_RESPONSE(fl_method_success_response_new(value));
  fl_method_call_respond(call, response, nullptr);
}

static gboolean close_window(gpointer data) {
  gtk_window_close(GTK_WINDOW(data));
  return G_SOURCE_REMOVE;
}

static void open_quick(MyApplication* self, FlValue* request, FlMethodCall* caller) {
  if (self->quick_window != nullptr) {
    auto* pending = g_new(PendingQuick, 1);
    pending->request = fl_value_ref(request);
    pending->caller = caller != nullptr ? FL_METHOD_CALL(g_object_ref(caller)) : nullptr;
    g_queue_push_tail(&self->pending_quick, pending);
    gtk_window_present(self->quick_window);
    return;
  }
  self->quick_request = fl_value_ref(request);
  if (caller != nullptr) self->open_call = FL_METHOD_CALL(g_object_ref(caller));
  gchar marker[] = "--quick-add-window";
  gchar* args[] = {marker, nullptr};
  create_window(self, args, TRUE);
}

static void quick_method_call_handler(FlMethodChannel*, FlMethodCall* call, gpointer data) {
  auto* window = GTK_WINDOW(data);
  auto* self = MY_APPLICATION(gtk_window_get_application(window));
  const gchar* method = fl_method_call_get_name(call);
  FlValue* args = fl_method_call_get_args(call);
  if (window == self->main_window && g_str_equal(method, "open") &&
      args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
    open_quick(self, args, call);
  } else if (window == self->quick_window && g_str_equal(method, "takeRequest")) {
    respond(call, self->quick_request);
    g_clear_pointer(&self->quick_request, fl_value_unref);
  } else if (window == self->quick_window && args != nullptr &&
             fl_value_get_type(args) == FL_VALUE_TYPE_BOOL && g_str_equal(method, "setBusy")) {
    self->busy = fl_value_get_bool(args);
    respond(call, nullptr);
  } else if (window == self->quick_window && args != nullptr &&
             fl_value_get_type(args) == FL_VALUE_TYPE_BOOL && g_str_equal(method, "close")) {
    self->saved = fl_value_get_bool(args);
    self->busy = FALSE;
    respond(call, nullptr);
    g_idle_add_full(G_PRIORITY_DEFAULT_IDLE, close_window, g_object_ref(window), g_object_unref);
  } else {
    g_autoptr(FlMethodResponse) reply = FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
    fl_method_call_respond(call, reply, nullptr);
  }
}

static gboolean prevent_busy_close(GtkWidget* widget, GdkEvent*, MyApplication* self) {
  return GTK_WINDOW(widget) == self->quick_window && self->busy;
}

static void window_destroyed(GtkWidget* widget, MyApplication* self) {
  if (GTK_WINDOW(widget) == self->quick_window) {
    self->quick_window = nullptr;
    g_clear_pointer(&self->quick_request, fl_value_unref);
    if (self->open_call != nullptr) {
      g_autoptr(FlValue) saved = fl_value_new_bool(self->saved);
      respond(self->open_call, saved);
      g_clear_object(&self->open_call);
    }
    self->saved = self->busy = FALSE;
    auto* next = static_cast<PendingQuick*>(g_queue_pop_head(&self->pending_quick));
    if (next != nullptr) {
      open_quick(self, next->request, next->caller);
      fl_value_unref(next->request);
      g_clear_object(&next->caller);
      g_free(next);
    }
  } else {
    self->main_window = nullptr;
    g_clear_object(&self->open_call);
    for (GList* item = self->pending_quick.head; item != nullptr; item = item->next) {
      g_clear_object(&static_cast<PendingQuick*>(item->data)->caller);
    }
  }
}

static void window_method_call_handler(FlMethodChannel* channel,
                                      FlMethodCall* method_call,
                                      gpointer user_data) {
  FlValue* args = fl_method_call_get_args(method_call);
  g_autoptr(FlMethodResponse) response = nullptr;
  const gchar* method = fl_method_call_get_name(method_call);
  GtkWindow* window = GTK_WINDOW(user_data);
  if (g_strcmp0(method, "setTitle") == 0 &&
      args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_STRING) {
    const gchar* title = fl_value_get_string(args);
    gtk_window_set_title(window, title);
    GtkWidget* titlebar = gtk_window_get_titlebar(window);
    if (GTK_IS_HEADER_BAR(titlebar)) {
      gtk_header_bar_set_title(GTK_HEADER_BAR(titlebar), title);
    }
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else if (g_strcmp0(method, "closeWindow") == 0) {
    g_idle_add_full(G_PRIORITY_DEFAULT_IDLE, close_window, g_object_ref(window),
                    g_object_unref);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else {
    response = FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  }
  g_autoptr(GError) error = nullptr;
  if (!fl_method_call_respond(method_call, response, &error)) {
    g_warning("Failed to send window method response: %s", error->message);
  }
}

static GtkWindow* create_window(MyApplication* self, gchar** args, gboolean quick) {
  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(self)));
  const gchar* title = quick ? "词条工具 · KeyTao" : "KeyTao";
  if (quick) {
    self->quick_window = window;
    gtk_window_set_type_hint(window, GDK_WINDOW_TYPE_HINT_DIALOG);
    gtk_window_set_keep_above(window, TRUE);
    gtk_window_set_position(window, GTK_WIN_POS_CENTER);
  } else {
    self->main_window = window;
  }
  g_signal_connect(window, "delete-event", G_CALLBACK(prevent_busy_close), self);
  g_signal_connect(window, "destroy", G_CALLBACK(window_destroyed), self);

  // Use a header bar when running in GNOME as this is the common style used
  // by applications and is the setup most users will be using (e.g. Ubuntu
  // desktop).
  // If running on X and not using GNOME then just use a traditional title bar
  // in case the window manager does more exotic layout, e.g. tiling.
  // If running on Wayland assume the header bar will work (may need changing
  // if future cases occur).
  gboolean use_header_bar = TRUE;
#ifdef GDK_WINDOWING_X11
  GdkScreen* screen = gtk_window_get_screen(window);
  if (GDK_IS_X11_SCREEN(screen)) {
    const gchar* wm_name = gdk_x11_screen_get_window_manager_name(screen);
    if (g_strcmp0(wm_name, "GNOME Shell") != 0) {
      use_header_bar = FALSE;
    }
  }
#endif
  if (use_header_bar) {
    GtkHeaderBar* header_bar = GTK_HEADER_BAR(gtk_header_bar_new());
    gtk_widget_show(GTK_WIDGET(header_bar));
    gtk_header_bar_set_title(header_bar, title);
    gtk_header_bar_set_show_close_button(header_bar, TRUE);
    gtk_window_set_titlebar(window, GTK_WIDGET(header_bar));
  }

  gtk_window_set_title(window, title);
  gtk_window_set_icon_name(window, "keytao-app");
  gtk_window_set_default_size(window, quick ? 520 : 1280, quick ? 520 : 720);

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_dart_entrypoint_arguments(project, args);

  FlView* view = fl_view_new(project);
  GdkRGBA background_color;
  // Background defaults to black, override it here if necessary, e.g. #00000000
  // for transparent.
  gdk_rgba_parse(&background_color, "#000000");
  fl_view_set_background_color(view, &background_color);
  gtk_widget_show(GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));

  g_autoptr(FlStandardMethodCodec) window_codec = fl_standard_method_codec_new();
  FlMethodChannel* window_channel = fl_method_channel_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)),
      "ink.rea.keytao/window", FL_METHOD_CODEC(window_codec));
  fl_method_channel_set_method_call_handler(
      window_channel, window_method_call_handler, window, nullptr);
  // The channel must outlive this function; the window owns the reference.
  g_object_set_data_full(G_OBJECT(window), "keytao-window-channel",
                         window_channel, g_object_unref);
  FlMethodChannel* quick_channel = fl_method_channel_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)),
      "ink.rea.keytao/quick-add", FL_METHOD_CODEC(window_codec));
  fl_method_channel_set_method_call_handler(quick_channel, quick_method_call_handler, window, nullptr);
  g_object_set_data_full(G_OBJECT(window), "keytao-quick-channel", quick_channel, g_object_unref);

  // Show the window when Flutter renders.
  // Requires the view to be realized so we can start rendering.
  g_signal_connect(view, "first-frame", G_CALLBACK(first_frame_cb), nullptr);
  gtk_widget_realize(GTK_WIDGET(view));

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));

  gtk_widget_grab_focus(GTK_WIDGET(view));
  return window;
}

// Forward the untouched argv, including headless Dart CLI options, to command_line.
static gboolean my_application_local_command_line(GApplication*, gchar***, int*) {
  return FALSE;
}

static void my_application_activate(GApplication* application) {
  auto* self = MY_APPLICATION(application);
  if (self->main_window != nullptr) gtk_window_present(self->main_window);
  else create_window(self, nullptr, FALSE);
}

static gint my_application_command_line(GApplication* application, GApplicationCommandLine* line) {
  auto* self = MY_APPLICATION(application);
  gint count;
  g_auto(GStrv) argv = g_application_command_line_get_arguments(line, &count);
  if (count == 2) {
    const gchar* arg = argv[1];
    if (g_str_equal(arg, "keytao://ime/quick-add") || g_str_equal(arg, "keytao://ime/add-word") ||
        g_str_has_prefix(arg, "keytao://ime/add-word?") ||
        g_str_equal(arg, "keytao://ime/edit-code-order") || g_str_has_prefix(arg, "keytao://ime/edit-code-order?") ||
        g_str_equal(arg, "keytao://ime/insert-code-word") || g_str_has_prefix(arg, "keytao://ime/insert-code-word?")) {
      g_autoptr(FlValue) request = fl_value_new_map();
      if (g_str_equal(arg, "keytao://ime/quick-add")) {
        fl_value_set_string_take(request, "pending", fl_value_new_bool(TRUE));
      } else {
        fl_value_set_string_take(request, "url", fl_value_new_string(arg));
      }
      open_quick(self, request, nullptr);
      return 0;
    }
    if (g_str_equal(arg, "--quick-add-window")) return 64;
  }
  if (self->main_window == nullptr) {
    create_window(self, argv + 1, FALSE);
  } else {
    gtk_window_present(self->main_window);
    auto* channel = FL_METHOD_CHANNEL(g_object_get_data(G_OBJECT(self->main_window), "keytao-window-channel"));
    for (int i = 1; i < count; ++i) {
      if (!g_str_has_prefix(argv[i], "keytao://ime/")) continue;
      g_autoptr(FlValue) url = fl_value_new_string(argv[i]);
      fl_method_channel_invoke_method(channel, "openAppUrl", url, nullptr, nullptr, nullptr);
    }
  }
  return 0;
}

static void my_application_class_init(MyApplicationClass* klass) {
  G_APPLICATION_CLASS(klass)->activate = my_application_activate;
  G_APPLICATION_CLASS(klass)->local_command_line = my_application_local_command_line;
  G_APPLICATION_CLASS(klass)->command_line = my_application_command_line;
}
static void my_application_init(MyApplication* self) { g_queue_init(&self->pending_quick); }

MyApplication* my_application_new(gboolean standalone_command) {
  // Set the program name to the application ID, which helps various systems
  // like GTK and desktop environments map this running application to its
  // corresponding .desktop file. This ensures better integration by allowing
  // the application to be recognized beyond its binary name.
  g_set_prgname(APPLICATION_ID);
  // Keep the published desktop entry's X11 window class across upgrades.
  gdk_set_program_class("keytao-app");

  return MY_APPLICATION(g_object_new(my_application_get_type(),
                                     "application-id", APPLICATION_ID, "flags",
                                     G_APPLICATION_HANDLES_COMMAND_LINE |
                                         (standalone_command ? G_APPLICATION_NON_UNIQUE : 0), nullptr));
}
