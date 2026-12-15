#ifndef TEST_COVERAGE_ATTRIBUTION_OBSERVER_H
#define TEST_COVERAGE_ATTRIBUTION_OBSERVER_H

#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Starts a scope: the coverage counters that move until the matching
/// `test_coverage_attribution_scope_end` are attributed to the test named by `module`, `suite`
/// and `name`. Does nothing unless the process collects attribution.
void test_coverage_attribution_scope_begin(const char *module, const char *suite, const char *name);

/// Ends the scope `test_coverage_attribution_scope_begin` started and records it.
void test_coverage_attribution_scope_end(const char *module, const char *suite, const char *name);

/// Whether the process collects attribution: it was given `TEST_COVERAGE_ATTRIBUTION_DIR` and the
/// copy of the library that records for it could start writing there.
bool test_coverage_attribution_is_recording(void);

/// Whether the skip list (`TEST_COVERAGE_ATTRIBUTION_SKIP_FILE`) names the test, matched the way
/// XCTest tests are.
bool test_coverage_attribution_is_skipped(const char *module, const char *suite, const char *name);

/// Lists the test in `unskippable.tsv`: it's marked to run even when the skip list names it, and
/// `listed` says whether the list does. Does nothing unless the process collects attribution.
void test_coverage_attribution_report_unskippable(const char *module, const char *suite, const char *name, bool listed);

#ifdef __cplusplus
}
#endif

#endif
