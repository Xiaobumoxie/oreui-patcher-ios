#ifndef OREUI_INJECT_H
#define OREUI_INJECT_H

#include <stddef.h>

/* Append LC_LOAD_DYLIB commands for the given paths ("@executable_path/x.dylib")
   into the Mach-O at `path`, using the padding after the load commands.
   Returns 0 on success; err describes the failure otherwise. */
int inject_add_dylibs(const char *path, const char *const *names, int count,
                      char *err, size_t errlen);

/* How many bytes are free between the end of the load commands and the first
   section data. Useful for diagnostics. */
long inject_free_header_space(const char *path, char *err, size_t errlen);

#endif
