/*
 * backtrace() for cross-built libduckdb, linked in by build_duckdb.sh.
 *
 * DuckDB captures a stack trace for every InternalException with glibc's
 * backtrace(), which unwinds with the system's libgcc_s. On 32-bit ARM
 * (EHABI) unwinding a frame calls that frame's personality routine; in a
 * zig-built libduckdb that is the bundled libc++abi, which calls back into
 * the bundled LLVM libunwind with libgcc_s's context. The layouts differ and
 * the process segfaults (seen as a crash in unw_set_reg on armv7).
 *
 * This backtrace() walks the stack with the bundled unwinder instead, the
 * same one DuckDB's exceptions use. Hidden visibility keeps it private to
 * libduckdb: DuckDB's own call binds to it, nothing else in the process does.
 */
#include <stdint.h>
#include <unwind.h>

struct bt_state {
  void **buf;
  int max;
  int n;
};

static _Unwind_Reason_Code bt_step(struct _Unwind_Context *ctx, void *arg) {
  struct bt_state *s = (struct bt_state *)arg;
  uintptr_t ip = _Unwind_GetIP(ctx);
  if (ip == 0 || s->n >= s->max)
    return _URC_END_OF_STACK;
  s->buf[s->n++] = (void *)ip;
  return _URC_NO_REASON;
}

__attribute__((visibility("hidden"))) int backtrace(void **buf, int max) {
  struct bt_state s = {buf, max, 0};
  if (max <= 0)
    return 0;
  _Unwind_Backtrace(bt_step, &s);
  return s.n;
}
