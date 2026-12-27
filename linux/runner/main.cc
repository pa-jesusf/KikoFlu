#include "my_application.h"

// libmpv otherwise shares mpv's mixer entry and saved volume. Set process
// defaults before GTK and Flutter start threads or open an audio connection.
static void configure_audio_identity() {
  // PipeWire accepts SPA objects and bare property lists. In both cases,
  // put user properties last so they take precedence over the defaults.
  constexpr char defaults[] =
      "application.name=KikoFlu application.id=" APPLICATION_ID
      " application.icon-name=" APPLICATION_ID
      " node.name=KikoFlu node.description=KikoFlu ";
  const gchar* props = g_getenv("PIPEWIRE_PROPS");
  while (props && g_ascii_isspace(*props)) ++props;
  g_autofree gchar* pipewire =
      props && *props == '{' ? g_strconcat("{ ", defaults, props + 1, nullptr)
                             : g_strconcat(defaults, props, nullptr);
  g_setenv("PIPEWIRE_PROPS", pipewire, TRUE);

  // PulseAudio uses underscores for the icon key. Keep both aggregate and
  // per-property user settings. Only the name is already supplied by mpv.
  const gchar* pulse = g_getenv("PULSE_PROP");
  g_autofree gchar* pulse_props =
      g_strconcat("application.id=" APPLICATION_ID
                  " application.icon_name=" APPLICATION_ID " ",
                  pulse, nullptr);
  g_setenv("PULSE_PROP", pulse_props, TRUE);
  const gchar* name = g_getenv("PULSE_PROP_application.name");
  g_setenv("PULSE_PROP_OVERRIDE_application.name", name ? name : "KikoFlu",
           FALSE);
}

int main(int argc, char** argv) {
  configure_audio_identity();
  g_autoptr(MyApplication) app = my_application_new();
  return g_application_run(G_APPLICATION(app), argc, argv);
}
