#include "ReplyChooserKeys.h"
#include <Carbon/Carbon.h>

AXError AppleReplyChooserKey(AXUIElementRef _Nonnull application, pid_t expectedPID,
                             bool confirmFolder, bool keyDown, uint64_t latestStart,
                             bool * _Nonnull posted) {
    *posted = false;
    // Always attempt release on the same retained application after key-down.
    if (keyDown) {
        pid_t pid = 0;
        if (expectedPID <= 0 || AXUIElementGetPid(application, &pid) != kAXErrorSuccess ||
            pid != expectedPID) {
            return kAXErrorIllegalArgument;
        }
        if (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) >= latestStart) {
            return kAXErrorCannotComplete;
        }
    }
    *posted = true;
    // Swift checks panel focus before this application-targeted call.
    // The C shim exposes a deprecated API that Swift cannot import.
    // Never fall back to a global keyboard event.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    AXError result = AXUIElementPostKeyboardEvent(application,
                                                 confirmFolder ? '\r' : '/',
                                                 confirmFolder ? kVK_Return : kVK_ANSI_Slash,
                                                 keyDown);
#pragma clang diagnostic pop
    return result;
}
