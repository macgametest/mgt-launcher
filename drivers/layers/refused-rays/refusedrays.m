/* The Mac half of our d3d12.dll for The Witcher 3 on D3DMetal (refusedrays.c loads it before D3DMetal).
 *
 * With ray tracing on, the game also makes the shaders of its path tracing, whether that is on or not. One of them
 * (PTRGS_SharcUpdateFinal, its light cache) needs a 64-bit compare-exchange, which Metal has not: it refuses the pipeline
 * ("unlowered function call to air.atomic.global.cmpxchg.weak.i64"), D3DMetal (4.0b4) ends the thread that asked, and the
 * game waits for it for good, before play.
 *
 * D3DMetal makes a ray tracing pipeline in one of two ways: a kernel for each shader that starts rays (more than two of
 * them: this game), or one kernel of its own, RaygenIndirection, with the game's shaders as linked functions. When a
 * pipeline is refused for this reason, the part that needs the instruction is found by trying, and the pipeline is made
 * again with an empty function in its place. The part is remembered, so the next time it is left out at once. Every other
 * pipeline is passed on as it is; one refused for another reason stays refused, with a line in the log.
 *
 * With path tracing off the game does not use the shader. With it on, light would be missing.
 * The idea is from rainler/witcher3-sikarugir-rt-workaround (MIT); this code is our own. No file of the game's or of
 * Apple's is changed. */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <objc/runtime.h>
#include <stdio.h>

static IMP real_make, real_handle, real_handle_name;
static id<MTLFunction> empty, empty_kernel;
static NSMutableSet<NSString *> *known;          /* the shaders that need the instruction; also the lock */
static const char left_out;                      /* on a pipeline: the names of its linked functions that were left out */

/* "log " in front: the launcher keeps the line in a normal start's log too */
static void say(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
static void say(NSString *format, ...)
{
    va_list args;
    va_start(args, format);
    NSString *text = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    fprintf(stderr, "log refused-rays: %.2000s\n", text.UTF8String);
}

/* The class's own method replaced, its parents' left alone. *old is set first: another thread may come in at once. */
static BOOL replace(Class c, SEL sel, IMP mine, IMP *old)
{
    Method m = class_getInstanceMethod(c, sel);
    IMP real = m ? method_getImplementation(m) : NULL;
    if (!real || real == mine) return NO;
    *old = real;
    if (!class_addMethod(c, sel, mine, method_getTypeEncoding(m))) method_setImplementation(class_getInstanceMethod(c, sel), mine);
    return YES;
}

/* The driver fills its tables with the linked functions' handles: the empty one's for a function that was left out */
static id handle(id self, SEL sel, id<MTLFunction> f)
{
    NSSet *names = objc_getAssociatedObject(self, &left_out);
    return ((id (*)(id, SEL, id))real_handle)(self, sel, [names containsObject:f.name] ? empty : f);
}
static id handle_name(id self, SEL sel, NSString *name)
{
    NSSet *names = objc_getAssociatedObject(self, &left_out);
    return ((id (*)(id, SEL, id))real_handle_name)(self, sel, [names containsObject:name] ? empty.name : name);
}

/* the functions whose names are in `out` replaced by the empty one, which stands in a list once */
static NSArray *swapped(NSArray<id<MTLFunction>> *list, NSSet *out)
{
    if (!list) return nil;
    NSMutableArray *result = [NSMutableArray array];
    for (id<MTLFunction> f in list)
    {
        BOOL take = [out containsObject:f.name];
        if (!take || ![result containsObject:empty]) [result addObject:take ? empty : f];
    }
    return result;
}
static MTLComputePipelineDescriptor *without(MTLComputePipelineDescriptor *d, NSSet *out)
{
    MTLComputePipelineDescriptor *other = [d copy];
    /* its linked functions stay: the driver asks the pipeline for them */
    if ([out containsObject:d.computeFunction.name]) { other.computeFunction = empty_kernel; return other; }
    MTLLinkedFunctions *linked = d.linkedFunctions, *l = [linked copy];
    NSMutableDictionary *groups = linked.groups ? [NSMutableDictionary dictionary] : nil;
    l.functions = swapped(linked.functions, out);
    l.binaryFunctions = swapped(linked.binaryFunctions, out);
    l.privateFunctions = swapped(linked.privateFunctions, out);
    for (NSString *g in linked.groups) groups[g] = swapped(linked.groups[g], out);
    l.groups = groups;
    other.linkedFunctions = l;
    return other;
}

static NSSet<NSString *> *linked_names(MTLComputePipelineDescriptor *d)
{
    MTLLinkedFunctions *l = d.linkedFunctions;
    NSMutableSet *names = [NSMutableSet set];
    for (NSArray *list in @[l.functions ?: @[], l.binaryFunctions ?: @[], l.privateFunctions ?: @[]])
        for (id<MTLFunction> f in list) if (f.functionType == MTLFunctionTypeVisible && f.name) [names addObject:f.name];
    return names;
}

static BOOL is_missing_atomic(NSError *e)
{
    NSString *t = e.localizedDescription ?: @"";
    return [t containsString:@"air.atomic."] && [t containsString:@"cmpxchg"] && [t containsString:@".i64"];
}

typedef id (*make_t)(id, SEL, id, MTLPipelineOption, MTLComputePipelineReflection **, NSError **);

static id make_without(id self, SEL sel, MTLComputePipelineDescriptor *d, NSSet *out, MTLPipelineOption o, MTLComputePipelineReflection **r, NSError **e)
{
    id done = ((make_t)real_make)(self, sel, without(d, out), o, r, e);
    if (!done || [out containsObject:d.computeFunction.name]) return done;
    objc_setAssociatedObject(done, &left_out, out, OBJC_ASSOCIATION_COPY);
    @synchronized (known)
    {
        if (!real_handle) replace(object_getClass(done), @selector(functionHandleWithFunction:), (IMP)handle, &real_handle);
        if (!real_handle_name) replace(object_getClass(done), NSSelectorFromString(@"functionHandleWithName:"), (IMP)handle_name, &real_handle_name);
    }
    return done;
}

static id make(id self, SEL sel, MTLComputePipelineDescriptor *d, MTLPipelineOption o, MTLComputePipelineReflection **r, NSError **e)
{
    make_t real = (make_t)real_make;
    NSError *__autoreleasing own = nil, *__autoreleasing *error = e ? e : &own;
    NSString *kernel = d.computeFunction.name ?: @"";
    NSMutableSet *out;

    @synchronized (known)
    {
        out = [known mutableCopy];
    }
    if (out.count)
    {
        NSMutableSet *mine = [linked_names(d) mutableCopy];
        [mine addObject:kernel];
        [out intersectSet:mine];
        id done = out.count ? make_without(self, sel, d, out, o, r, error) : nil;
        if (done) return done;
    }

    id done = real(self, sel, d, o, r, error);
    if (done || !*error) return done;
    if (!is_missing_atomic(*error))
    {
        say(@"%@ is refused for another reason, left as it is: %@", kernel, (*error).localizedDescription);
        return nil;
    }

    /* Which one is it: the kernel itself (refused with all its linked functions empty), or some of these? */
    NSError *__autoreleasing why = nil;
    NSSet *names = linked_names(d);
    out = [NSMutableSet set];
    if (!real(self, sel, without(d, names), 0, NULL, &why) && is_missing_atomic(why)) [out addObject:kernel];
    else for (NSString *name in names)
    {
        NSMutableSet *others = [names mutableCopy];
        [others removeObject:name];
        why = nil;
        if (!real(self, sel, without(d, others), 0, NULL, &why) && is_missing_atomic(why)) [out addObject:name];
    }
    NSError *__autoreleasing second = nil;
    if (!out.count || !(done = make_without(self, sel, d, out, o, r, &second)))
    {
        say(@"%@ needs what Metal has not, and nothing was found to leave out: %@", kernel, second.localizedDescription ?: @"");
        return nil;
    }
    @synchronized (known)
    {
        [known unionSet:out];
    }
    *error = nil;
    for (NSString *name in out)
    {
        NSRange number = [name rangeOfString:@"[0-9]{12,}$" options:NSRegularExpressionSearch];
        say(@"%@ needs a 64-bit compare-exchange, which Metal has not: an empty shader in its place", number.length ? [name substringToIndex:number.location] : name);
    }
    return done;
}

/* Wine calls this once, when refusedrays.c asks for this library */
__attribute__((visibility("default"))) int __wine_unix_lib_init(void)
{
    static dispatch_once_t once;
    dispatch_once(&once, ^{ @autoreleasepool {
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        NSError *error = nil;
        id<MTLLibrary> library = [device newLibraryWithSource:@"[[visible]] void mgt_empty() {} kernel void mgt_empty_kernel() {}" options:nil error:&error];
        known = [NSMutableSet set];
        empty = [library newFunctionWithName:@"mgt_empty"];
        empty_kernel = [library newFunctionWithName:@"mgt_empty_kernel"];
        if (!empty || !empty_kernel
            || !replace(object_getClass(device), @selector(newComputePipelineStateWithDescriptor:options:reflection:error:), (IMP)make, &real_make))
            say(@"not active: %@", error.localizedDescription ?: @"Metal's way to make a pipeline was not found");
    } });
    return 0;
}
