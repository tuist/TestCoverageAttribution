// Per-test coverage attribution for Xcode test runs.
//
// Linked into a test target, this library records which coverage counters each test moves, and
// by how much, while the tests run. It never calls the LLVM profile runtime, whose symbols are
// hidden per image: it finds the `__llvm_prf_cnts` section of every instrumented image, copies
// it when a scope starts, and when the scope ends records the counters that changed. Counters
// are never zeroed, so Xcode's own coverage report is untouched.
//
// Nothing happens unless $TEST_COVERAGE_ATTRIBUTION_DIR names where to write (through xcodebuild,
// TEST_RUNNER_TEST_COVERAGE_ATTRIBUTION_DIR), so a test target can link it unconditionally.
//
// Scopes:
//   - an XCTest test, from XCTestObservation, registered when the test bundle loads;
//   - a Swift Testing test, from the `.coverageAttribution` trait, which calls
//     test_coverage_attribution_scope_begin/end around the test body (Swift Testing has no
//     observation center a library can join);
//   - a gap: whatever ran between two scopes (class setUp, a suite's one-time bootstrap,
//     leaked background work), recorded with the scope that follows or the suite that closed.
//
// Output, under $TEST_COVERAGE_ATTRIBUTION_DIR/<pid>/:
//   images.tsv     image index, counters byte size, __llvm_prf_data address, __llvm_prf_cnts
//                  address, path
//   <n>.data       the image's raw __llvm_prf_data section
//   <n>.names      the image's raw __llvm_prf_names section
//   records.bin    one record per scope, see write_record()
//   launches.tsv   one line per process a UI test launched, see record_launch()
//   unskippable.tsv one line per unskippable test that ran, see write_unskippable()
//
// Skipping: $TEST_COVERAGE_ATTRIBUTION_SKIP_FILE (through xcodebuild,
// TEST_RUNNER_TEST_COVERAGE_ATTRIBUTION_SKIP_FILE), an absolute path, names a file of tests not to
// run: XCTest tests are removed before XCTest runs them, and the trait cancels Swift Testing tests.
// See load_skip_list(). It works with or without recording. Tests marked unskippable always run, see
// xctest_is_unskippable() and the trait's `.unskippable`.
#import <Foundation/Foundation.h>
#import "TestCoverageAttributionObserver.h"
#include <dlfcn.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <mach-o/getsect.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <pthread.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <unistd.h>

enum { kRecordGap = 0, kRecordXCTest = 1, kRecordSwiftTesting = 2 };
enum { kFlagOverlapped = 1 };
// 1: each image's counter indices are followed by how much each counter moved.
enum { kRecordVersion = 1 };

typedef struct {
    uint64_t *counters;
    uint64_t *snapshot;
    unsigned long counters_size;
} instrumented_image;

static instrumented_image *images;
static unsigned images_count;
static bool images_discovered;
static char out_dir[PATH_MAX];
static FILE *records;
static uint32_t *scratch;
static uint64_t *scratch_deltas;
static size_t scratch_len;
static uint8_t *record_buffer;
static size_t record_capacity;
static size_t record_length;
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static unsigned active_scopes;
static bool scopes_overlapped;
static char bundle_name[NAME_MAX];
static FILE *launches;
static bool launches_failed;
static NSString *current_suite;
static NSString *current_test;
static NSMutableSet<NSNumber *> *listed_launches;
static FILE *unskippable;
static bool unskippable_failed;
static NSMutableSet<NSString *> *reported_unskippable;

static const uint8_t *section(const struct mach_header_64 *h, const char *name, unsigned long *size) {
    const uint8_t *p = getsectiondata(h, "__DATA", name, size);
    if (!p) p = getsectiondata(h, "__DATA_CONST", name, size);
    if (!p) p = getsectiondata(h, "__DATA_DIRTY", name, size);
    return p;
}

// Recording stops at the first thing that fails, and what was written for the process is removed:
// a reader then finds no output for it, rather than records whose counters it can't map, which
// would read as tests that ran nothing. The tests run on as if nothing were linked.
static void stop_recording(void) {
    if (!records) return;
    fclose(records);
    records = NULL;
    char file[PATH_MAX];
    snprintf(file, sizeof file, "%s/images.tsv", out_dir);
    unlink(file);
    snprintf(file, sizeof file, "%s/records.bin", out_dir);
    unlink(file);
}

// Whether the section is written in full; an image without it has nothing to write.
static bool dump_section(const struct mach_header_64 *h, const char *name, unsigned index, const char *extension) {
    unsigned long size = 0;
    const uint8_t *p = section(h, name, &size);
    if (!p) return true;
    char file[PATH_MAX];
    snprintf(file, sizeof file, "%s/%u.%s", out_dir, index, extension);
    FILE *f = fopen(file, "wb");
    if (!f) return false;
    bool written = fwrite(p, 1, size, f) == size;
    return fclose(f) == 0 && written;
}

// Images loaded after the first scope (a framework the tests dlopen late) are not picked up;
// their code is then missing from the evidence, which the per-target floor covers.
static void discover_images(void) {
    if (images_discovered) return;
    images_discovered = true;
    unsigned n = _dyld_image_count();
    images = calloc(n ? n : 1, sizeof(instrumented_image));
    char file[PATH_MAX];
    snprintf(file, sizeof file, "%s/images.tsv", out_dir);
    FILE *f = images ? fopen(file, "w") : NULL;
    bool ok = f != NULL;
    for (unsigned i = 0; ok && i < n; i++) {
        const struct mach_header_64 *h = (const struct mach_header_64 *)_dyld_get_image_header(i);
        if (!h || h->magic != MH_MAGIC_64) continue;
        unsigned long size = 0;
        uint8_t *cnts = (uint8_t *)section(h, "__llvm_prf_cnts", &size);
        if (!cnts || size == 0) continue;
        unsigned long data_size = 0;
        const uint8_t *data = section(h, "__llvm_prf_data", &data_size);
        if (!data) continue;
        instrumented_image *img = &images[images_count];
        img->counters = (uint64_t *)cnts;
        img->snapshot = malloc(size);
        img->counters_size = size;
        ok = img->snapshot
            && fprintf(f, "%u\t%lu\t%llu\t%llu\t%s\n", images_count, size, (unsigned long long)(uintptr_t)data,
                       (unsigned long long)(uintptr_t)cnts, _dyld_get_image_name(i)) >= 0
            && dump_section(h, "__llvm_prf_data", images_count, "data")
            && dump_section(h, "__llvm_prf_names", images_count, "names");
        if (!ok) break;
        size_t words = size / sizeof(uint64_t);
        if (words > scratch_len) scratch_len = words;
        images_count++;
    }
    if (f && fclose(f) != 0) ok = false;
    if (ok) {
        scratch = malloc((scratch_len ? scratch_len : 1) * sizeof(uint32_t));
        scratch_deltas = malloc((scratch_len ? scratch_len : 1) * sizeof(uint64_t));
        ok = scratch && scratch_deltas;
    }
    if (!ok) stop_recording();
}

static void take_snapshot(void) {
    for (unsigned i = 0; i < images_count; i++) {
        memcpy(images[i].snapshot, images[i].counters, images[i].counters_size);
    }
}

// A record is built in memory and appended in one write, so whatever reaches the file is a prefix
// of the finished record. A reader stops at a cut-off one; a record whose image count were written
// before its images would read as a test that ran nothing.
// The buffer is kept between records and starts small, so the tests' records exercise its growth.
static bool append(const void *bytes, size_t size) {
    if (size == 0) return true;
    if (record_length + size > record_capacity) {
        size_t capacity = record_capacity ? record_capacity : 64;
        while (capacity < record_length + size) capacity *= 2;
        uint8_t *grown = realloc(record_buffer, capacity);
        if (!grown) return false;
        record_buffer = grown;
        record_capacity = capacity;
    }
    memcpy(record_buffer + record_length, bytes, size);
    record_length += size;
    return true;
}

static bool append_string(const char *s) {
    uint32_t len = s ? (uint32_t)strlen(s) : 0;
    return append(&len, sizeof len) && append(s, len);
}

// Record: u8 kind, u8 flags, u8 version, u8 zero, then the length-prefixed (u32) module, suite
// and name, then u32 image count and per image u32 index, u32 count, count u32 counter indices
// (the 8-byte counters that changed since the snapshot) and count u64 deltas (by how much).
// The deltas are what tells which lines ran: a region's count is an expression over counters.
// Images nothing touched are left out, and so is a gap in which nothing ran.
static bool counters_changed(void) {
    for (unsigned i = 0; i < images_count; i++) {
        if (memcmp(images[i].counters, images[i].snapshot, images[i].counters_size) != 0) return true;
    }
    return false;
}

static void write_record(uint8_t kind, uint8_t flags, const char *module, const char *suite, const char *name) {
    if (!records || !scratch || !scratch_deltas) return;
    if (kind == kRecordGap && !counters_changed()) return;
    uint8_t header[4] = {kind, flags, kRecordVersion, 0};
    uint32_t touched_images = 0;
    record_length = 0;
    bool ok = append(header, sizeof header) && append_string(module) && append_string(suite) && append_string(name);
    size_t count_offset = record_length;
    ok = ok && append(&touched_images, sizeof touched_images);
    for (unsigned i = 0; ok && i < images_count; i++) {
        size_t words = images[i].counters_size / sizeof(uint64_t);
        const uint64_t *c = images[i].counters;
        const uint64_t *s = images[i].snapshot;
        uint32_t count = 0;
        for (size_t w = 0; w < words; w++) {
            if (c[w] != s[w]) {
                scratch[count] = (uint32_t)w;
                scratch_deltas[count++] = c[w] - s[w];
            }
        }
        if (count == 0) continue;
        uint32_t index = i;
        ok = append(&index, sizeof index) && append(&count, sizeof count)
            && append(scratch, count * sizeof(uint32_t)) && append(scratch_deltas, count * sizeof(uint64_t));
        touched_images++;
    }
    if (ok) {
        memcpy(record_buffer + count_offset, &touched_images, sizeof touched_images);
        ok = fwrite(record_buffer, 1, record_length, records) == record_length && fflush(records) == 0;
    }
    if (!ok) stop_recording();
}

// Swift Testing runs tests concurrently unless the scheme or the suite serializes them. Scopes
// that run at the same time share one snapshot, so each holds the others' work and misses its
// own from before the last one ended: once a scope starts while another is active, every scope
// that ends until none is active is marked overlapped, and whoever reads the records leaves it
// out of per-test evidence.
static void scope_begin(const char *module, const char *suite, const char *name) {
    pthread_mutex_lock(&lock);
    if (records) {
        discover_images();
        if (active_scopes == 0) {
            write_record(kRecordGap, 0, module, suite, "");
            take_snapshot();
        } else {
            scopes_overlapped = true;
        }
        active_scopes++;
    }
    pthread_mutex_unlock(&lock);
}

static void scope_end(const char *module, const char *suite, const char *name) {
    pthread_mutex_lock(&lock);
    if (records && active_scopes > 0) {
        write_record(kRecordSwiftTesting, scopes_overlapped ? kFlagOverlapped : 0, module, suite, name);
        active_scopes--;
        if (active_scopes == 0) scopes_overlapped = false;
        take_snapshot();
    }
    pthread_mutex_unlock(&lock);
}

// UI tests: the app a test drives runs in a process of its own, which the observer can't see.
// Xcode profiles that process on its own (`<uuid>-<pid>.profraw` beside the run's merged profile),
// so recording which test launched which process is enough for a reader to attribute it. Each
// time -[XCUIApplication launch] or -activate returns, the app's pid is appended to launches.tsv
// as `pid\tmodule\tsuite\tname`: the running test, or an empty name for a launch outside one, such
// as a class setUp. A pid is written once, with the scope that launched it: activating a running app
// returns its pid again, and the process's single profile can't be split between the scopes that
// later activate it. The pid comes from the private `processID` property; without it nothing is
// written.
static void write_launch(pid_t pid) {
    if (launches_failed || !out_dir[0]) return;
    if (!launches) {
        char file[PATH_MAX];
        snprintf(file, sizeof file, "%s/launches.tsv", out_dir);
        launches = fopen(file, "a");
        if (!launches) {
            launches_failed = true;
            return;
        }
    }
    const char *suite = current_suite.UTF8String ?: "";
    const char *name = current_test.UTF8String ?: "";
    if (fprintf(launches, "%d\t%s\t%s\t%s\n", pid, bundle_name, suite, name) < 0 || fflush(launches) != 0) {
        fclose(launches);
        launches = NULL;
        launches_failed = true;
    }
}

static void record_launch(id application) {
    pid_t pid = 0;
    @try {
        pid = [[application valueForKey:@"processID"] intValue];
    } @catch (NSException *exception) {
        return;
    }
    if (pid <= 0) return;
    pthread_mutex_lock(&lock);
    if (!listed_launches) listed_launches = [NSMutableSet set];
    if (![listed_launches containsObject:@(pid)]) {
        [listed_launches addObject:@(pid)];
        write_launch(pid);
    }
    pthread_mutex_unlock(&lock);
}

static IMP original_launch;
static IMP original_activate;

static void launch_hook(id self, SEL _cmd) {
    ((void (*)(id, SEL))original_launch)(self, _cmd);
    record_launch(self);
}

static void activate_hook(id self, SEL _cmd) {
    ((void (*)(id, SEL))original_activate)(self, _cmd);
    record_launch(self);
}

// The original is kept before the hook is installed, so a call racing the installation still has
// one to forward to. A method the class inherits gets an override that forwards to the inherited one.
static void hook(Class cls, NSString *selector_name, IMP replacement, IMP *original) {
    SEL selector = NSSelectorFromString(selector_name);
    Method method = class_getInstanceMethod(cls, selector);
    if (!method) return;
    *original = method_getImplementation(method);
    if (!class_addMethod(cls, selector, replacement, method_getTypeEncoding(method))) {
        method_setImplementation(method, replacement);
    }
}

static void observe_launches(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class application = NSClassFromString(@"XCUIApplication");
        if (!application) return;
        hook(application, @"launch", (IMP)launch_hook, &original_launch);
        hook(application, @"activate", (IMP)activate_hook, &original_activate);
    });
}

// Unskippable tests: the tests marked to run even when the skip list names them, so a runner that
// writes the list can stop listing them. Each unskippable test that runs is appended to
// unskippable.tsv once, when it starts, as `module\tsuite\tname\tlisted`, named as its record
// names it; `listed` is 1 when the skip list names it, which makes the run a forced one, and 0
// otherwise. A name with a tab or a line break isn't written, since it can't be told apart.
// Called with the lock held.
static void write_unskippable(const char *module, const char *suite, const char *name, bool listed) {
    if (unskippable_failed || !out_dir[0] || !module || !suite || !name) return;
    if (strpbrk(module, "\t\r\n") || strpbrk(suite, "\t\r\n") || strpbrk(name, "\t\r\n")) return;
    NSString *key = [NSString stringWithFormat:@"%s\t%s\t%s", module, suite, name];
    if (!key || [reported_unskippable containsObject:key]) return;
    if (!unskippable) {
        char file[PATH_MAX];
        snprintf(file, sizeof file, "%s/unskippable.tsv", out_dir);
        unskippable = fopen(file, "a");
        if (!unskippable) {
            unskippable_failed = true;
            return;
        }
    }
    if (!reported_unskippable) reported_unskippable = [NSMutableSet set];
    [reported_unskippable addObject:key];
    if (fprintf(unskippable, "%s\t%s\t%s\t%d\n", module, suite, name, listed ? 1 : 0) < 0 || fflush(unskippable) != 0) {
        fclose(unskippable);
        unskippable = NULL;
        unskippable_failed = true;
    }
}

static void report_unskippable(const char *module, const char *suite, const char *name, bool listed) {
    pthread_mutex_lock(&lock);
    write_unskippable(module, suite, name, listed);
    pthread_mutex_unlock(&lock);
}

// A process records through one copy of the library, the first to load: a second copy (another
// test bundle, or a framework that links it too) would observe the same tests twice. The owner
// publishes its scope functions in the environment, keyed by the process, and the other copies
// forward to them, so the trait works from whichever copy it was linked with.
typedef struct {
    void (*begin)(const char *, const char *, const char *);
    void (*end)(const char *, const char *, const char *);
    void (*report_unskippable)(const char *, const char *, const char *, bool);
} scope_functions;

static const scope_functions own_functions = {scope_begin, scope_end, report_unskippable};
static const char *const kOwnerVariable = "TEST_COVERAGE_ATTRIBUTION_OWNER";

static const scope_functions *process_owner(void) {
    const char *value = getenv(kOwnerVariable);
    if (!value) return NULL;
    long long pid = 0;
    unsigned long long address = 0;
    if (sscanf(value, "%lld:%llx", &pid, &address) != 2 || pid != getpid()) return NULL;
    return (const scope_functions *)(uintptr_t)address;
}

static const scope_functions *owner(void) {
    if (records) return &own_functions;
    return process_owner();
}

// PROTOTYPE: prints each scope as it opens and closes, to show where and when they arrive.
static void trace(const char *event, const char *module, const char *suite, const char *name) {
    if (!getenv("TEST_COVERAGE_ATTRIBUTION_TRACE")) return;
    uint64_t thread = 0;
    pthread_threadid_np(NULL, &thread);
    fprintf(stderr, "[tca] %s pid=%d thread=%llu %s/%s/%s\n", event, getpid(), (unsigned long long)thread, module, suite,
            name);
}

void test_coverage_attribution_scope_begin(const char *module, const char *suite, const char *name) {
    trace("begin", module, suite, name);
    const scope_functions *functions = owner();
    if (functions) functions->begin(module, suite, name);
}

void test_coverage_attribution_scope_end(const char *module, const char *suite, const char *name) {
    trace("end", module, suite, name);
    const scope_functions *functions = owner();
    if (functions) functions->end(module, suite, name);
}

void test_coverage_attribution_report_unskippable(const char *module, const char *suite, const char *name, bool listed) {
    const scope_functions *functions = owner();
    if (functions) functions->report_unskippable(module, suite, name, listed);
}

// XCTest's names: `-[Suite test]` for Objective-C, `-[Module.Suite test]` for Swift; the
// selector of a throwing or asynchronous Swift test ends in `AndReturnError:` or
// `WithCompletionHandler:`. The reader normalizes the selector; this only splits.
static void split_xctest_name(NSString *name, NSString **suite, NSString **method) {
    *suite = @"";
    *method = name ?: @"";
    if (![name hasPrefix:@"-["] || ![name hasSuffix:@"]"]) return;
    NSString *inner = [name substringWithRange:NSMakeRange(2, name.length - 3)];
    NSRange space = [inner rangeOfString:@" "];
    if (space.location == NSNotFound) return;
    NSString *class_name = [inner substringToIndex:space.location];
    NSRange dot = [class_name rangeOfString:@"." options:NSBackwardsSearch];
    *suite = dot.location == NSNotFound ? class_name : [class_name substringFromIndex:dot.location + 1];
    *method = [inner substringFromIndex:space.location + 1];
}

// The suites XCTest runs a class's tests in, as opposed to the bundle's and the run's.
static bool is_class_suite(NSString *name) {
    return name && ![name hasSuffix:@".xctest"] && ![name isEqualToString:@"All tests"]
        && ![name isEqualToString:@"Selected tests"];
}

// Skip list: one test per line, `module/suite/name`, the way xcodebuild's -skip-testing names a
// test and the records name it: the test bundle, the class without its Swift module, and the test
// as the result bundle names it (`testAdd()`) or as its selector (`testAdd`,
// `testAddAndReturnError:`, `testAddWithCompletionHandler:`). A Swift Testing suite nested in
// another is its whole path, `module/Outer/Inner/name`: the first component is the module, the
// last the test, and everything between the suite. Blank lines, lines with fewer than three
// components (a whole module is skipped with -skip-testing, and a suite can gain tests the list
// doesn't know) and tests that don't exist are ignored. An unreadable file skips nothing.
//
// The listed tests are removed from +[XCTestCase defaultTestSuite], the suite XCTest builds for
// each class, both when it lists the tests (parallel runs hand the listed tests out to their
// clones) and when it runs them. A removed test isn't in the result bundle, and a class whose
// tests are all removed doesn't run its class setUp. Swift Testing tests don't go through XCTest's
// suites: the `.coverageAttribution` trait asks test_coverage_attribution_is_skipped() and cancels
// the listed ones.
static NSSet<NSString *> *skipped_tests;
static IMP original_default_test_suite;

// A test's name without what tells its forms apart: `testAdd()`, `testAddAndReturnError:` and
// `testAddWithCompletionHandler:` are all `testAdd`.
static NSString *normalized_test_name(NSString *name) {
    for (NSString *suffix in @[@"()", @"AndReturnError:", @"WithCompletionHandler:"]) {
        if ([name hasSuffix:suffix]) return [name substringToIndex:name.length - suffix.length];
    }
    return name;
}

static NSString *skip_identifier(NSString *module, NSString *suite, NSString *name) {
    return [NSString stringWithFormat:@"%@/%@/%@", module, suite, normalized_test_name(name)];
}

static void load_skip_list(void) {
    const char *path = getenv("TEST_COVERAGE_ATTRIBUTION_SKIP_FILE");
    if (!path || !*path) return;
    NSString *contents = [NSString stringWithContentsOfFile:@(path) encoding:NSUTF8StringEncoding error:nil];
    NSMutableSet<NSString *> *tests = [NSMutableSet set];
    for (NSString *line in [contents componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        NSArray<NSString *> *components = [[line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet]
            componentsSeparatedByString:@"/"];
        if (components.count < 3 || [components containsObject:@""]) continue;
        NSString *suite = [[components subarrayWithRange:NSMakeRange(1, components.count - 2)] componentsJoinedByString:@"/"];
        [tests addObject:skip_identifier(components.firstObject, suite, components.lastObject)];
    }
    if (tests.count > 0) skipped_tests = tests;
}

// The list is read once, by the constructor, and never changes after: no lock is needed.
// A test in a nested suite also matches a line that names it by its innermost suite alone
// (`module/Inner/name`), as Tuist did before it recorded the whole path.
bool test_coverage_attribution_is_skipped(const char *module, const char *suite, const char *name) {
    if (!skipped_tests || !module || !suite || !name) return false;
    NSString *module_name = @(module), *suite_path = @(suite), *test_name = @(name);
    if (!module_name || !suite_path || !test_name) return false;
    if ([skipped_tests containsObject:skip_identifier(module_name, suite_path, test_name)]) return true;
    NSRange slash = [suite_path rangeOfString:@"/" options:NSBackwardsSearch];
    if (slash.location == NSNotFound) return false;
    NSString *innermost = [suite_path substringFromIndex:slash.location + 1];
    return [skipped_tests containsObject:skip_identifier(module_name, innermost, test_name)];
}

// Unskippable XCTest tests: a class marks them with class methods the observer looks up by name, so
// the test target needs nothing from the package to declare them, from Swift (`@objc static let`)
// or Objective-C:
//   +unskippableTests  NSArray of NSString, tests that always run, in any form the skip list takes;
//   +skippableTests    NSArray of NSString, tests the skip list can skip under +isUnskippable;
//   +isUnskippable     BOOL, every test of the class always runs.
// The most specific wins: a test the lists name follows them, unskippableTests first, and any other
// follows the class. A subclass inherits them, and overrides them as usual. A method with another
// return type is ignored.

// The class method's return type, or 0 when the class has no such method.
static char class_method_type(Class cls, SEL selector) {
    Method method = class_getClassMethod(cls, selector);
    if (!method) return 0;
    char type[8] = {0};
    method_getReturnType(method, type, sizeof type);
    return type[0];
}

static bool class_lists_test(Class cls, NSString *selector_name, NSString *name) {
    SEL selector = NSSelectorFromString(selector_name);
    if (class_method_type(cls, selector) != '@') return false;
    id tests = ((id (*)(Class, SEL))objc_msgSend)(cls, selector);
    if (![tests isKindOfClass:[NSArray class]]) return false;
    for (id test in tests) {
        if ([test isKindOfClass:[NSString class]] && [normalized_test_name(test) isEqualToString:name]) return true;
    }
    return false;
}

static bool class_is_unskippable(Class cls) {
    SEL selector = NSSelectorFromString(@"isUnskippable");
    // BOOL is `bool` on arm64 and `signed char` on x86_64.
    char type = class_method_type(cls, selector);
    if (type != 'B' && type != 'c') return false;
    return ((BOOL (*)(Class, SEL))objc_msgSend)(cls, selector);
}

static bool xctest_is_unskippable(Class cls, NSString *method) {
    NSString *name = normalized_test_name(method);
    if (!cls || !name) return false;
    if (class_lists_test(cls, @"unskippableTests", name)) return true;
    if (class_lists_test(cls, @"skippableTests", name)) return false;
    return class_is_unskippable(cls);
}

// A class's suite holds its tests. When some are listed, the suite is kept and its tests replaced
// through XCTestSuite's private -setTests:, since the suite is what runs the class setUp and
// tearDown; an XCTest without it runs every test. When all are listed, an empty suite takes its
// place, so the class setUp doesn't run.
static id suite_without_skipped_tests(Class test_class, id suite) {
    Class test_case = NSClassFromString(@"XCTestCase");
    NSArray *tests = [suite valueForKey:@"tests"];
    if (!test_case || ![tests isKindOfClass:[NSArray class]]) return suite;
    NSString *module = [NSBundle bundleForClass:test_class].bundleURL.lastPathComponent.stringByDeletingPathExtension ?: @"";
    NSMutableArray *kept = [NSMutableArray arrayWithCapacity:tests.count];
    for (id test in tests) {
        if ([test isKindOfClass:test_case]) {
            NSString *test_suite, *method;
            split_xctest_name([test name], &test_suite, &method);
            if ([skipped_tests containsObject:skip_identifier(module, test_suite, method)]
                && !xctest_is_unskippable([test class], method))
                continue;
        }
        [kept addObject:test];
    }
    if (kept.count == tests.count) return suite;
    if (kept.count == 0) {
        Class xctest_suite = NSClassFromString(@"XCTestSuite");
        SEL with_name = NSSelectorFromString(@"testSuiteWithName:");
        if (![xctest_suite respondsToSelector:with_name]) return suite;
        return ((id (*)(Class, SEL, NSString *))objc_msgSend)(xctest_suite, with_name, [suite name]);
    }
    SEL set_tests = NSSelectorFromString(@"setTests:");
    if (![suite respondsToSelector:set_tests]) return suite;
    ((void (*)(id, SEL, NSArray *))objc_msgSend)(suite, set_tests, kept);
    return suite;
}

static id default_test_suite_hook(Class self, SEL _cmd) {
    id suite = ((id (*)(Class, SEL))original_default_test_suite)(self, _cmd);
    @try {
        return suite_without_skipped_tests(self, suite);
    } @catch (NSException *exception) {
        return suite;
    }
}

static void skip_listed_tests(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class test_case = NSClassFromString(@"XCTestCase");
        Method method = test_case ? class_getClassMethod(test_case, NSSelectorFromString(@"defaultTestSuite")) : NULL;
        if (!method) return;
        original_default_test_suite = method_getImplementation(method);
        method_setImplementation(method, (IMP)default_test_suite_hook);
    });
}

@interface TestCoverageAttributionObserver : NSObject
@end

@implementation TestCoverageAttributionObserver

- (void)testBundleWillStart:(NSBundle *)testBundle {
    pthread_mutex_lock(&lock);
    NSString *name = testBundle.bundleURL.lastPathComponent.stringByDeletingPathExtension ?: @"";
    strlcpy(bundle_name, name.UTF8String, sizeof bundle_name);
    discover_images();
    take_snapshot();
    pthread_mutex_unlock(&lock);
    observe_launches();
}

- (void)testSuiteWillStart:(id)testSuite {
    NSString *name = [testSuite name];
    [self setScopeSuite:is_class_suite(name) ? name : nil test:nil];
    [self gapForSuite:nil];
}

- (void)testCaseWillStart:(id)testCase {
    NSString *suite, *method;
    split_xctest_name([testCase name], &suite, &method);
    [self gapForSuite:suite];
    [self setScopeSuite:suite test:method];
    [self reportIfUnskippable:testCase suite:suite method:method];
}

// The skip list is matched as when the test's class built its suite, with its bundle as the module.
- (void)reportIfUnskippable:(id)testCase suite:(NSString *)suite method:(NSString *)method {
    @try {
        Class test_class = [testCase class];
        if (!xctest_is_unskippable(test_class, method)) return;
        NSString *module = [NSBundle bundleForClass:test_class].bundleURL.lastPathComponent.stringByDeletingPathExtension ?: @"";
        bool listed = [skipped_tests containsObject:skip_identifier(module, suite, method)];
        report_unskippable(bundle_name, suite.UTF8String, method.UTF8String, listed);
    } @catch (NSException *exception) {
    }
}

- (void)testCaseDidFinish:(id)testCase {
    NSString *suite, *method;
    split_xctest_name([testCase name], &suite, &method);
    pthread_mutex_lock(&lock);
    write_record(kRecordXCTest, 0, bundle_name, suite.UTF8String, method.UTF8String);
    take_snapshot();
    pthread_mutex_unlock(&lock);
    [self setScopeSuite:suite test:nil];
}

- (void)testSuiteDidFinish:(id)testSuite {
    NSString *name = [testSuite name];
    [self gapForSuite:is_class_suite(name) ? name : nil];
    [self setScopeSuite:nil test:nil];
}

- (void)testBundleDidFinish:(NSBundle *)testBundle {
    [self gapForSuite:nil];
}

- (void)setScopeSuite:(NSString *)suite test:(NSString *)test {
    pthread_mutex_lock(&lock);
    current_suite = suite;
    current_test = test;
    pthread_mutex_unlock(&lock);
}

- (void)gapForSuite:(NSString *)suite {
    pthread_mutex_lock(&lock);
    write_record(kRecordGap, 0, bundle_name, suite.UTF8String ?: "", "");
    take_snapshot();
    pthread_mutex_unlock(&lock);
}

@end

static TestCoverageAttributionObserver *observer;

// XCTest is looked up at run time so the library links against nothing a process may lack; the
// protocol conformance the center insists on is added the same way. A process without XCTest,
// or an XCTest that refuses the observer, runs its tests as if nothing were linked.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
static void register_observer(void) {
    Class center = NSClassFromString(@"XCTestObservationCenter");
    Protocol *observation = NSProtocolFromString(@"XCTestObservation");
    if (!center || !observation) return;
    class_addProtocol([TestCoverageAttributionObserver class], observation);
    @try {
        observer = [TestCoverageAttributionObserver new];
        id shared = [center performSelector:NSSelectorFromString(@"sharedTestObservationCenter")];
        [shared performSelector:NSSelectorFromString(@"addTestObserver:") withObject:observer];
    } @catch (NSException *exception) {
        observer = nil;
    }
}
#pragma clang diagnostic pop

// PROTOTYPE: adds the `.coverageAttribution` trait to every Swift Testing test without the user
// writing it. Swift Testing discovers tests from `__swift5_tests` records (Documentation/ABI/
// TestContent.md), each with an accessor that writes the test's generator, an `async` closure that
// returns the `Test`. Before discovery runs, each `test` record's accessor is replaced by one that
// calls the original and wraps the generator so the test it returns carries the trait
// (test_coverage_attribution_wrap_generator(), in the Swift target). The trait then does what it
// does when written by hand: scopes and the skip list.
typedef bool (*swt_accessor)(void *out, const void *type, const void *hint, uintptr_t reserved);
typedef struct {
    uint32_t kind;
    uint32_t reserved1;
    swt_accessor accessor;
    uintptr_t context;
    uintptr_t reserved2;
} swt_record;
enum { kTestContentKind = 0x74657374 /* 'test' */, kWrappedMarker = 0x74636177 /* 'tcaw' */ };

extern void test_coverage_attribution_wrap_generator(void *generator) __attribute__((weak_import));

static swt_accessor original_accessors[4096];
static unsigned wrapped_count;
static pthread_mutex_t inject_lock = PTHREAD_MUTEX_INITIALIZER;

static bool call_original_accessor(unsigned i, void *out, const void *type, const void *hint, uintptr_t reserved) {
    bool stored = original_accessors[i](out, type, hint, reserved);
    if (stored) test_coverage_attribution_wrap_generator(out);
    return stored;
}

#include "Trampolines.h"

static void inject_trait(const struct mach_header *mh, intptr_t slide) {
    (void)slide;
    unsigned long size = 0;
    uint8_t *start = getsectiondata((const struct mach_header_64 *)mh, "__DATA_CONST", "__swift5_tests", &size);
    if (!start || size < sizeof(swt_record)) return;
    swt_record *records_start = (swt_record *)start;
    size_t count = size / sizeof(swt_record);
    uintptr_t page = (uintptr_t)getpagesize();
    uintptr_t first = (uintptr_t)start & ~(page - 1);
    size_t length = ((uintptr_t)start + size - first + page - 1) & ~(page - 1);
    pthread_mutex_lock(&inject_lock);
    // __DATA_CONST is read-only once dyld has bound it; it's made writable only while patching.
    if (mprotect((void *)first, length, PROT_READ | PROT_WRITE) == 0) {
        for (size_t i = 0; i < count && wrapped_count < kTrampolineCount; i++) {
            swt_record *record = &records_start[i];
            // The marker keeps a second copy of the observer in the process from wrapping twice.
            if (record->kind != kTestContentKind || !record->accessor || record->reserved1 == kWrappedMarker) continue;
            original_accessors[wrapped_count] = record->accessor;
            record->accessor = trampolines[wrapped_count];
            record->reserved1 = kWrappedMarker;
            wrapped_count++;
        }
        mprotect((void *)first, length, PROT_READ);
    }
    pthread_mutex_unlock(&inject_lock);
}

static void start_injecting(void) {
    if (!test_coverage_attribution_wrap_generator) return;
    if (!getenv("TEST_COVERAGE_ATTRIBUTION_DIR") && !getenv("TEST_COVERAGE_ATTRIBUTION_SKIP_FILE")) return;
    // Called for every image already loaded, then for each one loaded later.
    _dyld_register_func_for_add_image(inject_trait);
}

// A test bundle loads after XCTest, so its classes are hooked before XCTest asks them for their
// tests. In a process that loads XCTest later, the main queue runs once it is up.
static void start_skipping(void) {
    load_skip_list();
    if (!skipped_tests) return;
    if (NSClassFromString(@"XCTestCase")) {
        skip_listed_tests();
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            skip_listed_tests();
        });
    }
}

__attribute__((constructor)) static void test_coverage_attribution_init(void) {
    start_injecting();
    start_skipping();
    const char *dir = getenv("TEST_COVERAGE_ATTRIBUTION_DIR");
    if (!dir || !*dir || process_owner()) return;
    mkdir(dir, 0755);
    snprintf(out_dir, sizeof out_dir, "%s/%d", dir, getpid());
    mkdir(out_dir, 0755);
    char file[PATH_MAX];
    snprintf(file, sizeof file, "%s/records.bin", out_dir);
    records = fopen(file, "wb");
    if (!records) return;
    char value[64];
    snprintf(value, sizeof value, "%d:%llx", getpid(), (unsigned long long)(uintptr_t)&own_functions);
    setenv(kOwnerVariable, value, 1);
    // A test bundle loads after XCTest, so the observer joins before the bundle's first test,
    // as a bundle's principal class would. In a process that loads XCTest later, the main queue
    // runs once it is up.
    if (NSClassFromString(@"XCTestObservationCenter")) {
        register_observer();
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            register_observer();
        });
    }
}
