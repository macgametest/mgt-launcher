// The driver's name on the Metal HUD (IDM_HUD_LINE=0: off): one line under the HUD's own,
// "MGT Kiln 1.85", so a picture or a look at the screen tells which driver and build runs.
// Apple documents no way to add a line. The HUD has a label interface of its own that is not public: on macOS 27 the
// class MTLHUDService, before it _CADeveloperHUDProperties (a label is inserted after one that exists, then given
// its text). That it exists and how it is called is known from DXMT's source (LGPL 2.1), which shows its version the
// same way; none of its code is here. Everything is looked up by name at run time: where a class or a method is
// missing the line is left out and the log says so. Nothing is drawn by the driver and no frame is touched.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <stdatomic.h>
#include "idm.h"

void idm_hud_line(void) {   // at each vkCreateSwapchainKHR until it has been done once
    static _Atomic int done;
    if (done) return;
    const char *e = getenv("IDM_HUD_LINE");
    if (e && !strcmp(e, "0")) { done = 1; return; }
    @autoreleasepool {
        bool service = [NSProcessInfo processInfo].operatingSystemVersion.majorVersion >= 27;
        Class c = objc_lookUpClass(service ? "MTLHUDService" : "_CADeveloperHUDProperties");
        SEL s_inst = sel_registerName("instance"), s_text = sel_registerName("updateLabel:value:");
        SEL s_add = sel_registerName(service ? "insertMetric:after:name:unit:nameColor:valueColor:visualType:options:" : "addLabel:after:");
        id hud = c && [c respondsToSelector:s_inst] ? ((id (*)(id, SEL))objc_msgSend)((id)c, s_inst) : nil;
        if (!hud || ![hud respondsToSelector:s_add] || ![hud respondsToSelector:s_text]) {
            done = 1;
            IDM_LOG("HUD line: not added (this macOS's Metal HUD has no %s with the calls expected)\n", service ? "MTLHUDService" : "_CADeveloperHUDProperties");
            return;
        }
        NSString *text = @KILN_VERSION;   // "MGT Kiln 1.83 (commit)": the part before the bracket
        NSRange r = [text rangeOfString:@" ("];
        if (r.location != NSNotFound) text = [text substringToIndex:r.location];
        NSString *key = @"com.macgametest.kiln.version", *after = @"com.apple.hud-graph.default";
        bool ok;
        if (service) ok = ((bool (*)(id, SEL, id, id, id, id, uint32_t, uint32_t, uint32_t, uint64_t))objc_msgSend)(hud, s_add, key, after, @"", @"", UINT32_MAX, UINT32_MAX, 1u, 0u);
        else ok = ((bool (*)(id, SEL, id, id))objc_msgSend)(hud, s_add, key, after);
        ((void (*)(id, SEL, id, id))objc_msgSend)(hud, s_text, key, text);
        done = 1;
        IDM_LOG("HUD line: \"%s\" %s (shown when the Metal HUD is on; IDM_HUD_LINE=0: off)\n", text.UTF8String, ok ? "added" : "asked for, the HUD answered no");
    }
}
