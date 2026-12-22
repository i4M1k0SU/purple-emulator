/* ffitarget.h, which ffi.h includes as <ffitarget.h>: configure's last step
   copies the target's own, src/aarch64/ffitarget.h, beside the ffi.h it makes
   (include/ffitarget.h of a build). Here it is that file itself, included
   rather than copied, so that it is always the submodule's. */
#include "../libffi/src/aarch64/ffitarget.h"
