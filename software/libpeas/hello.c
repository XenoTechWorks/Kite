/* The plugin peas-check loads: one GObject type, HelloThing, that's a GInitable, registered with
 * libpeas when the module is loaded (peas_register_types, which libpeas looks for). */
#include <libpeas.h>
#include <stdio.h>

typedef struct { GObject parent; } HelloThing;
typedef struct { GObjectClass parent; } HelloThingClass;

static gboolean hello_init(GInitable *initable, GCancellable *cancellable, GError **error)
{
    (void)initable; (void)cancellable; (void)error;
    printf("hello from a plugin\n");
    return TRUE;
}

static void hello_initable_iface_init(GInitableIface *iface) { iface->init = hello_init; }

G_DEFINE_DYNAMIC_TYPE_EXTENDED(HelloThing, hello_thing, G_TYPE_OBJECT, 0,
                               G_IMPLEMENT_INTERFACE_DYNAMIC(G_TYPE_INITABLE, hello_initable_iface_init))

static void hello_thing_init(HelloThing *self) { (void)self; }
static void hello_thing_class_init(HelloThingClass *klass) { (void)klass; }
static void hello_thing_class_finalize(HelloThingClass *klass) { (void)klass; }

G_MODULE_EXPORT void peas_register_types(PeasObjectModule *module)
{
    hello_thing_register_type(G_TYPE_MODULE(module));
    peas_object_module_register_extension_type(module, G_TYPE_INITABLE, hello_thing_get_type());
}
