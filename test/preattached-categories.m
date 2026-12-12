// TEST_CONFIG OS=macosx
// Classes in the macOS shared cache that have preattached categories store a
// tagged relative list-of-lists in their class_ro_t base lists. libobjc must
// still find the class's own base methods. CUICatalog is such a class and
// declares -initWithName:fromBundle:error: itself.

#include "test.h"
#include <objc/runtime.h>
#include <dlfcn.h>
#include <stdlib.h>

int main()
{
    setvbuf(stdout, NULL, _IONBF, 0);

    Dl_info info;
    if (dladdr((void *)class_getName, &info)) printf("image: %s\n", info.dli_fname);

    dlopen("/System/Library/PrivateFrameworks/CoreUI.framework/CoreUI", RTLD_LAZY);
    Class cls = objc_getClass("CUICatalog");
    if (!cls) {
        printf("SKIP: CUICatalog is not present\n");
        succeed(__FILE__);
    }

    SEL sel = sel_registerName("initWithName:fromBundle:error:");
    printf("CUICatalog: initWithName:fromBundle:error: %s\n",
               class_getInstanceMethod(cls, sel) ? "found" : "missing");
    testassert(class_getInstanceMethod(cls, sel) != NULL);

    unsigned int count = 0;
    free(class_copyMethodList(cls, &count));
    printf("CUICatalog: %u instance methods\n", count);
    testassert(count > 11);

    succeed(__FILE__);
}
