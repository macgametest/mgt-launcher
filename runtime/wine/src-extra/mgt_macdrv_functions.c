/* MGT: holds the "macdrv_functions" table that MTLd3D looks up by name. winemac.drv loads this library and fills the
 * table only when MGT_MACDRV_FUNCTIONS=1 (our Wine patch 0010), so other launches publish no table. Ten entries, in
 * the order CrossOver, DXMT and mtld3d use. */
__attribute__((visibility("default"))) void *macdrv_functions[10];
