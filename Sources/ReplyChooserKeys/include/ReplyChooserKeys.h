#pragma once
#include <ApplicationServices/ApplicationServices.h>
#include <stdbool.h>

// The caller supplies the retained application, never a global keyboard target.
// posted marks an attempted AX call, without confirming delivery.
AXError AppleReplyChooserKey(AXUIElementRef _Nonnull application, pid_t expectedPID,
                             bool confirmFolder, bool keyDown, uint64_t latestStart,
                             bool * _Nonnull posted);
