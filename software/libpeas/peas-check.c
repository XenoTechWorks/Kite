/* peas-check: loads a plugin through libpeas 2, as Budgie loads its applets, and says whether that
 * worked. The plugin (hello.c) is a C module; its extension is a GInitable, an interface GIO has,
 * so neither side needs the other's headers.
 *
 *     peas-check          prints what it does, ends 0 if the plugin loaded and ran */
#include <libpeas.h>
#include <stdio.h>

#define PLUGINS "/usr/lib/x86_64-linux-gnu/peas-check"

int main(void)
{
    PeasEngine *engine = peas_engine_new();
    peas_engine_add_search_path(engine, PLUGINS, NULL);
    printf("libpeas %d.%d.%d, plugins in %s\n", PEAS_MAJOR_VERSION, PEAS_MINOR_VERSION, PEAS_MICRO_VERSION, PLUGINS);

    PeasPluginInfo *info = peas_engine_get_plugin_info(engine, "hello");
    if (!info) {
        printf("FAIL: no plugin named hello\n");
        return 1;
    }
    printf("found %s: %s\n", peas_plugin_info_get_name(info), peas_plugin_info_get_description(info));
    if (!peas_engine_load_plugin(engine, info)) {
        printf("FAIL: it didn't load\n");
        return 1;
    }
    GObject *ext = peas_engine_create_extension(engine, info, G_TYPE_INITABLE, NULL);
    if (!ext) {
        printf("FAIL: it has no GInitable extension\n");
        return 1;
    }
    GError *error = NULL;
    if (!g_initable_init(G_INITABLE(ext), NULL, &error)) {
        printf("FAIL: %s\n", error ? error->message : "its extension failed");
        return 1;
    }
    printf("ok: the plugin loaded and ran\n");
    g_object_unref(ext);
    peas_engine_unload_plugin(engine, info);
    g_object_unref(engine);
    return 0;
}
