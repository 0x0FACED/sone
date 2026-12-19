#include "my_application.h"

#include <clocale>
#include <cstring>
#include <flutter_linux/flutter_linux.h>
#ifdef GDK_WINDOWING_X11
#include <gdk/gdkx.h>
#endif

#include "flutter/generated_plugin_registrant.h"

namespace {

struct ClipboardFilePayload {
  gchar* uri;
  gchar* gnome_copied;
};

void clipboard_file_get_cb(GtkClipboard* /*clipboard*/,
                           GtkSelectionData* selection_data,
                           guint info,
                           gpointer user_data) {
  auto* payload = static_cast<ClipboardFilePayload*>(user_data);
  if (info == 0) {
    gchar* uris[] = {payload->uri, nullptr};
    gtk_selection_data_set_uris(selection_data, uris);
  } else if (info == 1) {
    gtk_selection_data_set(
        selection_data,
        gdk_atom_intern_static_string("x-special/gnome-copied-files"), 8,
        reinterpret_cast<const guchar*>(payload->gnome_copied),
        static_cast<gint>(std::strlen(payload->gnome_copied)));
  }
}

void clipboard_file_clear_cb(GtkClipboard* /*clipboard*/, gpointer user_data) {
  auto* payload = static_cast<ClipboardFilePayload*>(user_data);
  g_free(payload->uri);
  g_free(payload->gnome_copied);
  delete payload;
}

void desktop_share_method_call_cb(FlMethodChannel* /*channel*/,
                                  FlMethodCall* method_call,
                                  gpointer /*user_data*/) {
  const gchar* method = fl_method_call_get_name(method_call);
  if (std::strcmp(method, "copyFileToClipboard") != 0) {
    fl_method_call_respond_not_implemented(method_call, nullptr);
    return;
  }
  FlValue* args = fl_method_call_get_args(method_call);
  if (fl_value_get_type(args) != FL_VALUE_TYPE_STRING) {
    g_autoptr(FlValue) result = fl_value_new_bool(FALSE);
    fl_method_call_respond_success(method_call, result, nullptr);
    return;
  }
  const gchar* path = fl_value_get_string(args);
  if (path == nullptr || !g_path_is_absolute(path) ||
      !g_file_test(path, G_FILE_TEST_IS_REGULAR)) {
    g_autoptr(FlValue) result = fl_value_new_bool(FALSE);
    fl_method_call_respond_success(method_call, result, nullptr);
    return;
  }
  gchar* uri = g_filename_to_uri(path, nullptr, nullptr);
  if (uri == nullptr) {
    g_autoptr(FlValue) result = fl_value_new_bool(FALSE);
    fl_method_call_respond_success(method_call, result, nullptr);
    return;
  }
  auto* payload = new ClipboardFilePayload{
      uri,
      g_strdup_printf("copy\n%s", uri),
  };
  GtkTargetEntry targets[] = {
      {const_cast<gchar*>("text/uri-list"), 0, 0},
      {const_cast<gchar*>("x-special/gnome-copied-files"), 0, 1},
  };
  GtkClipboard* clipboard = gtk_clipboard_get(GDK_SELECTION_CLIPBOARD);
  gboolean ok = gtk_clipboard_set_with_data(
      clipboard, targets, G_N_ELEMENTS(targets), clipboard_file_get_cb,
      clipboard_file_clear_cb, payload);
  if (ok) {
    gtk_clipboard_set_can_store(clipboard, targets, G_N_ELEMENTS(targets));
  } else {
    clipboard_file_clear_cb(clipboard, payload);
  }
  g_autoptr(FlValue) result = fl_value_new_bool(ok);
  fl_method_call_respond_success(method_call, result, nullptr);
}

void register_desktop_share_channel(FlView* view) {
  FlEngine* engine = fl_view_get_engine(view);
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  FlMethodChannel* channel = fl_method_channel_new(
      fl_engine_get_binary_messenger(engine), "dev.sone.sone/desktop_share",
      FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(
      channel, desktop_share_method_call_cb, nullptr, nullptr);
  // Keep channel alive for the engine's lifetime by attaching it to the view.
  g_object_set_data_full(G_OBJECT(view), "sone_desktop_share_channel", channel,
                         g_object_unref);
}

void desktop_window_method_call_cb(FlMethodChannel* /*channel*/,
                                   FlMethodCall* method_call,
                                   gpointer user_data) {
  const gchar* method = fl_method_call_get_name(method_call);
  auto* window = GTK_WINDOW(user_data);
  if (std::strcmp(method, "setTitleBarHidden") == 0) {
    FlValue* args = fl_method_call_get_args(method_call);
    if (fl_value_get_type(args) != FL_VALUE_TYPE_BOOL) {
      fl_method_call_respond_error(method_call, "invalid-argument",
                                   "Expected a boolean", nullptr, nullptr);
      return;
    }
    const gboolean visible = !fl_value_get_bool(args);
    // Keep the existing header and FlView attached when switching live.
    // Replacing a realized window's titlebar can unmap the whole window.
    GtkWidget* header = gtk_window_get_titlebar(window);
    gtk_window_set_decorated(window, visible);
    if (header != nullptr) {
      gtk_widget_set_visible(header, visible);
    }
    // An external X11 window manager can ignore decoration hints after map.
    const gboolean confirmed =
        header != nullptr || !gtk_widget_get_mapped(GTK_WIDGET(window));
    g_autoptr(FlValue) result = fl_value_new_bool(confirmed);
    fl_method_call_respond_success(method_call, result, nullptr);
    return;
  }
  if (std::strcmp(method, "raiseWindow") != 0) {
    fl_method_call_respond_not_implemented(method_call, nullptr);
    return;
  }
  if (window != nullptr) {
    gtk_window_deiconify(window);
    gtk_window_present(window);
  }
  g_autoptr(FlValue) result = fl_value_new_bool(window != nullptr);
  fl_method_call_respond_success(method_call, result, nullptr);
}

void register_desktop_window_channel(FlView* view, GtkWindow* window) {
  FlEngine* engine = fl_view_get_engine(view);
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  FlMethodChannel* channel = fl_method_channel_new(
      fl_engine_get_binary_messenger(engine), "dev.sone.sone/desktop_window",
      FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(
      channel, desktop_window_method_call_cb, window, nullptr);
  g_object_set_data_full(G_OBJECT(view), "sone_desktop_window_channel", channel,
                         g_object_unref);
}

}  // namespace

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

// Called when first Flutter frame received.
static void first_frame_cb(MyApplication* self, FlView* view) {
  gtk_widget_show(gtk_widget_get_toplevel(GTK_WIDGET(view)));
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);
  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));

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
    gtk_header_bar_set_title(header_bar, "sone");
    gtk_header_bar_set_show_close_button(header_bar, TRUE);
    gtk_window_set_titlebar(window, GTK_WIDGET(header_bar));
  } else {
    gtk_window_set_title(window, "sone");
  }

  gtk_window_set_default_size(window, 1280, 720);

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_dart_entrypoint_arguments(
      project, self->dart_entrypoint_arguments);

  FlView* view = fl_view_new(project);
  GdkRGBA background_color;
  // Background defaults to black, override it here if necessary, e.g. #00000000
  // for transparent.
  gdk_rgba_parse(&background_color, "#000000");
  fl_view_set_background_color(view, &background_color);
  gtk_widget_show(GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));

  // Show the window when Flutter renders.
  // Requires the view to be realized so we can start rendering.
  g_signal_connect_swapped(view, "first-frame", G_CALLBACK(first_frame_cb),
                           self);
  gtk_widget_realize(GTK_WIDGET(view));

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));
  register_desktop_share_channel(view);
  register_desktop_window_channel(view, window);

  // libmpv requires the C numeric locale after GTK initializes process locale.
  std::setlocale(LC_NUMERIC, "C");

  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// Implements GApplication::local_command_line.
static gboolean my_application_local_command_line(GApplication* application,
                                                  gchar*** arguments,
                                                  int* exit_status) {
  MyApplication* self = MY_APPLICATION(application);
  // Strip out the first argument as it is the binary name.
  self->dart_entrypoint_arguments = g_strdupv(*arguments + 1);

  g_autoptr(GError) error = nullptr;
  if (!g_application_register(application, nullptr, &error)) {
    g_warning("Failed to register: %s", error->message);
    *exit_status = 1;
    return TRUE;
  }

  g_application_activate(application);
  *exit_status = 0;

  return TRUE;
}

// Implements GApplication::startup.
static void my_application_startup(GApplication* application) {
  // MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application startup.

  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);
  std::setlocale(LC_NUMERIC, "C");
}

// Implements GApplication::shutdown.
static void my_application_shutdown(GApplication* application) {
  // MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application shutdown.

  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
  G_OBJECT_CLASS(my_application_parent_class)->dispose(object);
}

static void my_application_class_init(MyApplicationClass* klass) {
  G_APPLICATION_CLASS(klass)->activate = my_application_activate;
  G_APPLICATION_CLASS(klass)->local_command_line =
      my_application_local_command_line;
  G_APPLICATION_CLASS(klass)->startup = my_application_startup;
  G_APPLICATION_CLASS(klass)->shutdown = my_application_shutdown;
  G_OBJECT_CLASS(klass)->dispose = my_application_dispose;
}

static void my_application_init(MyApplication* self) {}

MyApplication* my_application_new() {
  // Set the program name to the application ID, which helps various systems
  // like GTK and desktop environments map this running application to its
  // corresponding .desktop file. This ensures better integration by allowing
  // the application to be recognized beyond its binary name.
  g_set_prgname(APPLICATION_ID);

  return MY_APPLICATION(g_object_new(my_application_get_type(),
                                     "application-id", APPLICATION_ID, "flags",
                                     G_APPLICATION_NON_UNIQUE, nullptr));
}
