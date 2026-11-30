#!/bin/sh
# iOS cross-compile source fixups for the Node.js tree.
# Applied after clone, before configure. Accumulates targeted deltas for iOS-SDK
# mismatches in Node's bundled deps (cheaper + more version-robust than .patch files).
# Handles both the V8 12.4 layout (Node 22) and the V8 14.6 layout (Node 26).
set -eux
SRC="${1:?usage: ios-source-fixups.sh <node-src-dir>}"
cd "$SRC"

# --- V8 runtime defaults: JIT + W^X-safe scheduling enabled ---
# The iOS GYP path leaves V8_LITE_MODE defined, which makes both `lite_mode`
# and `jitless` default true. That is why plain `node app.js` started jitless.
# This build's mprotect W^X patch also needs --predictable and --single-threaded
# to avoid racing code-range flips. Make all four defaults safe so plain
# `node app.js` just works. --jitless remains an explicit fallback, and
# --lite-mode still implies jitless if someone deliberately asks for it.
python3 - "deps/v8/src/flags/flag-definitions.h" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
orig = s
s = s.replace("DEFINE_BOOL(lite_mode, V8_LITE_MODE_BOOL,",
              "DEFINE_BOOL(lite_mode, false,")
s = s.replace("DEFINE_BOOL(jitless, V8_LITE_MODE_BOOL,",
              "DEFINE_BOOL(jitless, false,")
s = s.replace("DEFINE_BOOL(predictable, false,",
              "DEFINE_BOOL(predictable, true,")
s = s.replace("DEFINE_BOOL(single_threaded, false,",
              "DEFINE_BOOL(single_threaded, true,")
# Future-proof: newer V8 may gate jitless behind a readonly build-time flag.
s = s.replace("#define V8_JITLESS_BOOL true", "#define V8_JITLESS_BOOL false")
s = s.replace("DEFINE_BOOL_READONLY(jitless, true,",
              "DEFINE_BOOL(jitless, false,")
if s == orig:
    raise SystemExit("V8 flag-default anchors not found — Node layout changed?")
open(p, "w").write(s)
print("fixup: V8 defaults to JIT + predictable/single-threaded on iOS")
PY

# --- Rust crates: build for the iOS target, not the macOS host ---
# Node 26's Temporal support is implemented by Rust crates in deps/crates. For
# flavor=="ios" configure.py leaves cargo_rust_target empty, so `cargo rustc`
# emits a macOS libnode_crates.a and ld64 rejects it when linking the iOS
# binaries ("building for 'iOS', but linking ... built for 'macOS'"). Mirror the
# Windows cross-compile path and set the explicit iOS arm64 Rust target triple.
python3 - "configure.py" <<'PY'
import sys
f = sys.argv[1]
s = open(f).read()
old = """  o['variables']['cargo_rust_target'] = ''
  if flavor == 'win':
"""
new = """  # iOS cross-build: cargo must produce an iOS arm64 archive for the target
  # toolset; otherwise libnode_crates.a is built for macOS and ld64 rejects it.
  o['variables']['cargo_rust_target'] = (
      'aarch64-apple-ios' if flavor == 'ios' and target_arch == 'arm64' else '')
  if flavor == 'win':
"""
if old not in s:
    raise SystemExit("configure.py cargo_rust_target anchor not found — Node layout changed?")
if "aarch64-apple-ios" not in s:
    s = s.replace(old, new, 1)
open(f, "w").write(s)
print("fixup: configure.py builds Rust crates for aarch64-apple-ios")
PY

# --- Rust crates: host tools need a macOS archive, not the iOS one ---
# configure.py sets cargo_rust_target globally, so both toolsets currently
# build/link the same iOS libnode_crates.a. Host executables (mksnapshot,
# node_js2c, ...) are macOS binaries and ld64 rejects that archive. Override
# the cargo flags and library path for the host toolset only; the target
# toolset keeps the iOS archive from configure.py above. The override must
# live inside the target's 'variables' section: gyp only applies conditions
# there to variables used in the same target's actions/link_settings.
python3 - "deps/crates/crates.gyp" <<'PY'
import sys
f = sys.argv[1]
s = open(f).read()
old = """      'target_name': 'node_crates',
      'type': 'none',
      'toolsets': ['host', 'target'],
      'hard_dependency': 1,
"""
new = """      'target_name': 'node_crates',
      'type': 'none',
      'toolsets': ['host', 'target'],
      'hard_dependency': 1,
      'variables': {
        'conditions': [
          ['_toolset=="host"', {
            'conditions': [
              ['build_type=="Release"', {
                'cargo_build_flags': ['--release'],
                'node_crates_libpath': '<(SHARED_INTERMEDIATE_DIR)/release/<(STATIC_LIB_PREFIX)node_crates<(STATIC_LIB_SUFFIX)',
              }, {
                'cargo_build_flags': [],
                'node_crates_libpath': '<(SHARED_INTERMEDIATE_DIR)/debug/<(STATIC_LIB_PREFIX)node_crates<(STATIC_LIB_SUFFIX)',
              }],
            ],
          }],
        ],
      },
"""
if s.count(old) != 1:
    raise SystemExit("crates.gyp node_crates header anchor not found — layout changed?")
if "'_toolset==\"host\"'" not in s:
    s = s.replace(old, new, 1)
open(f, "w").write(s)
print("fixup: host toolset builds Rust crates for macOS; target stays iOS")
PY

# --- gyp make generator: drop GNU --start-group/--end-group ---
# For flavor=="ios" the make generator uses the Linux link template, which wraps the
# static libs in `-Wl,--start-group ... -Wl,--end-group`. Apple's ld64 (used for BOTH the
# macOS host tools and the iOS target on the runner) rejects those flags AND doesn't need
# them — it resolves archives with a global view, so circular deps are fine without a
# group. Strip them from every link template. This is far less invasive than remapping the
# flavor (which shifts obj.host lib paths and breaks the js2c host link).
python3 - "tools/gyp/pylib/gyp/generator/make.py" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
orig = s
s = s.replace(" -Wl,--start-group", "").replace(" -Wl,--end-group", "")
if s == orig:
    raise SystemExit("make.py --start-group strip matched nothing — Node layout changed?")
open(p, "w").write(s)
print("fixup: stripped -Wl,--start-group/--end-group from gyp make link templates")
PY

# --- Ninja: separate host/target SHARED_INTERMEDIATE_DIR ---
# Node's V8 gyp targets declare 'toolsets': ['host', 'target'] for actions that
# write to SHARED_INTERMEDIATE_DIR ($!PRODUCT_DIR/gen). With --cross-compiling,
# gyp's Ninja generator emits both toolsets into the same build.ninja graph, so
# Ninja rejects the duplicate output edges ("multiple rules generate
# .../js_protocol.stamp"). The make generator tolerated this because the two
# makefiles are separate. Redirect host-toolset generated files to gen.host;
# include dirs go through the same ExpandSpecial path, so both toolsets stay
# self-consistent.
python3 - "tools/gyp/pylib/gyp/generator/ninja.py" <<'PY'
import sys
f = sys.argv[1]
s = open(f).read()
old = '        if (PRODUCT_DIR := "$!PRODUCT_DIR") in path:\n'
new = '''        # Cross-compile: host/toolset actions share $!PRODUCT_DIR/gen with the
        # target toolset, which makes Ninja see duplicate output rules. Give the
        # host toolset its own generated-file subtree (include dirs use this
        # same expansion, so both toolsets remain consistent).
        if getattr(self, "toolset", "target") != "target":
            import re
            path = path.replace("$!PRODUCT_DIR/gen/", "$!PRODUCT_DIR/gen.host/")
            path = re.sub(r"\$!PRODUCT_DIR/gen(?![/\w.-])",
                          "$!PRODUCT_DIR/gen.host", path)
''' + old
if s.count(old) != 1:
    raise SystemExit("ninja.py ExpandSpecial anchor not found — gyp layout changed?")
if "gen.host" not in s:
    s = s.replace(old, new, 1)
open(f, "w").write(s)
print("fixup: Ninja host toolset uses gen.host (no duplicate shared outputs)")
PY

# --- Node crypto: macOS-only keychain CA reader ---
# src/crypto/crypto_context.cc guards its macOS system-keychain cert reader with
# `#ifdef __APPLE__`, but it uses SecTrustSettings* — a macOS-only Security API absent on
# iOS (where __APPLE__ is still defined). Narrow the guard to TARGET_OS_OSX so it's
# excluded on iOS. We don't need it: Node's bundled Mozilla roots handle TLS.
python3 - "src/crypto/crypto_context.cc" <<'PY'
import sys
f = sys.argv[1]
s = open(f).read()
orig = s
if "TargetConditionals.h" not in s:
    s = "#if defined(__APPLE__)\n#include <TargetConditionals.h>\n#endif\n" + s
s = s.replace("#ifdef __APPLE__", "#if defined(__APPLE__) && TARGET_OS_OSX")
if s == orig:
    raise SystemExit("crypto_context.cc fixup matched nothing — Node layout changed?")
open(f, "w").write(s)
print("fixup: crypto_context.cc macOS keychain code guarded with TARGET_OS_OSX")
PY

# --- link Darwin frameworks on iOS ---
# Frameworks are normally declared via xcode_settings.OTHER_LDFLAGS, which the gyp *make*
# generator only applies for flavor=="mac" — so flavor=="ios" links nothing. Abseil's tz
# lookup (via V8) needs CoreFoundation (_CFRelease/_CFTimeZone* etc.), and other deps want
# CoreServices/Security. Inject them as plain link_settings.libraries in target_defaults
# (honored by any flavor, applied to every linked target). All exist on the iOS SDK.
python3 - "common.gypi" <<'PY'
import sys
f = sys.argv[1]
s = open(f).read()
anchor = "['OS==\"mac\"', {\n        'defines': ['_DARWIN_USE_64_BIT_INODE=1'],"
inject = ("['OS==\"ios\"', {\n"
          "        'link_settings': { 'libraries': [\n"
          "          '-framework CoreFoundation',\n"
          "          '-framework CoreServices',\n"
          "          '-framework Security',\n"
          "        ] },\n"
          "      }],\n"
          "      ") + anchor
if anchor not in s:
    raise SystemExit("common.gypi anchor not found — Node layout changed?")
if "OS==\"ios\"" not in s:
    s = s.replace(anchor, inject, 1)
open(f, "w").write(s)
print("fixup: common.gypi links CoreFoundation/CoreServices/Security on iOS")
PY

# --- Faster cross-compile: -O2 instead of -O3 for Release ---
# This only changes how fast the host compiler optimizes the Node binary; it
# does not touch V8's JIT/Tiering code generation or the mprotect W^X patch.
# V8 is thousands of translation units, so -O3 dominates the 3-core runner's
# build time. -O2 is the standard release-friendly tradeoff here.
python3 - "common.gypi" <<'PY'
import sys
f = sys.argv[1]
s = open(f).read()
old = "        'cflags': [ '-O3' ],"
new = "        'cflags': [ '-O2' ],  # iOS cross-build: faster CI; JIT unchanged"
if old in s:
    s = s.replace(old, new, 1)
elif "'cflags': [ '-O2' ]" not in s:
    raise SystemExit("common.gypi -O3 anchor not found — Node layout changed?")
open(f, "w").write(s)
print("fixup: Release uses -O2 (faster cross-compile, full JIT unchanged)")
PY

# --- V8: don't use MAP_JIT on iOS ---
# platform-posix.cc requests MAP_JIT pages for all Darwin. On the A9 MAP_JIT returns EINVAL
# (it's an A11+/APRR feature), so we exclude iOS and let V8 fall back to plain anonymous
# pages that our mprotect W^X mechanism (below) can flip.
python3 - "deps/v8/src/base/platform/platform-posix.cc" <<'PY'
import sys
f = sys.argv[1]
s = open(f).read()
orig = s
s = s.replace(
    "#if V8_OS_DARWIN\n  // MAP_JIT is required to obtain writable and executable pages when the",
    "#if V8_OS_DARWIN && !defined(V8_OS_IOS)\n  // MAP_JIT is required to obtain writable and executable pages when the",
)
if s == orig:
    raise SystemExit("V8 MAP_JIT fixup matched nothing — V8 layout changed?")
open(f, "w").write(s)
print("fixup: V8 no longer uses MAP_JIT on iOS (falls back to plain pages + mprotect W^X)")
PY

# --- V8: full JIT on pre-APRR iOS (A9/A10) via mprotect W^X ---
# V8 only WRAPS its code-space writes (allocation, free-list, GC, patching) in
# "make-writable-first" scopes when V8_HAS_PTHREAD_JIT_WRITE_PROTECT is set — which
# build_config.h hard-codes OFF for real iOS devices. With it off, V8 assumes code memory is
# permanently RWX and writes unguarded; those writes then fault the instant a page is RX.
# Fix, 4-6 files:
#   (A) turn the macro ON for iOS device too -> activates ALL of V8's write wrapping
#       (the machinery is already correct for APRR Macs; it was just switched off).
#   (B/C) reroute the actual flip primitive from pthread_jit_write_protect_np (a no-op on
#       the A9) to mprotect over the registered code range(s).
#   (D) register the bounded JS code region, and skip the macOS-only RWX code-range setup
#       on iOS (iOS rejects RWX; committed code pages start RW).
#   (E) do the same for the WASM code space, which has its own code regions.
# Run node --predictable --single-threaded so the process-wide mprotect flip has no W^X
# race with a background compiler thread.
python3 - <<'PY'
def read(path):
    with open(path) as f:
        return f.read()

def patch(path, anchor, inject):
    s = read(path)
    if anchor not in s:
        raise SystemExit("anchor NOT found in " + path + " :: " + repr(anchor[:90]))
    with open(path, "w") as f:
        f.write(s.replace(anchor, inject, 1))

# (A) build_config.h: enable the pthread-JIT-write-protect macro on iOS device too.
# Node 22 (V8 12.4) and Node 26 (V8 14.6) differ in the surrounding condition.
old_a = '''#if defined(V8_HOST_ARCH_ARM64) && \\
    (defined(V8_OS_MACOS) || (defined(V8_OS_IOS) && TARGET_OS_SIMULATOR))
#define V8_HAS_PTHREAD_JIT_WRITE_PROTECT 1'''
new_a = '''#if defined(V8_HOST_ARCH_ARM64) && \\
    (defined(V8_OS_MACOS) || defined(V8_OS_IOS))
#define V8_HAS_PTHREAD_JIT_WRITE_PROTECT 1'''
v26_a = '''// pthread_jit_write_protect is only available on arm64 Mac.
#if defined(V8_HOST_ARCH_ARM64) && defined(V8_OS_MACOS)
#define V8_HAS_PTHREAD_JIT_WRITE_PROTECT 1
#else
#define V8_HAS_PTHREAD_JIT_WRITE_PROTECT 0
#endif'''
v26_a_inject = '''// pthread_jit_write_protect is only available on arm64 Mac; on real iOS we
// enable the same write-wrapping machinery but reroute the flip to mprotect
// W^X over registered code ranges (see platform-darwin.cc).
#if defined(V8_HOST_ARCH_ARM64) && \\
    (defined(V8_OS_MACOS) || defined(V8_OS_IOS))
#define V8_HAS_PTHREAD_JIT_WRITE_PROTECT 1
#else
#define V8_HAS_PTHREAD_JIT_WRITE_PROTECT 0
#endif'''
bc = "deps/v8/src/base/build_config.h"
if old_a in read(bc):
    patch(bc, old_a, new_a)
    print("fixup: build_config.h V8_HAS_PTHREAD_JIT_WRITE_PROTECT enabled for iOS (V8 12.4)")
elif v26_a in read(bc):
    patch(bc, v26_a, v26_a_inject)
    print("fixup: build_config.h V8_HAS_PTHREAD_JIT_WRITE_PROTECT enabled for iOS (V8 14.6)")
else:
    raise SystemExit("build_config.h JIT macro anchor not found — V8 layout changed?")

# (B) platform.h: declare RegisterJitRange alongside SetJitWriteProtected.
patch("deps/v8/src/base/platform/platform.h",
'''#if V8_HAS_PTHREAD_JIT_WRITE_PROTECT
V8_BASE_EXPORT void SetJitWriteProtected(int enable);
#endif''',
'''#if V8_HAS_PTHREAD_JIT_WRITE_PROTECT
V8_BASE_EXPORT void SetJitWriteProtected(int enable);
#if defined(V8_OS_IOS)
V8_BASE_EXPORT void RegisterJitRange(void* base, size_t size);
#endif
#endif''')

# (C) platform-darwin.cc: on iOS the flip is done directly with mprotect (exactly
# what the on-device probe validated) over each registered code range. The stock
# definition is guarded to NON-iOS; add the iOS one after its #endif.
patch("deps/v8/src/base/platform/platform-darwin.cc",
'''V8_BASE_EXPORT void SetJitWriteProtected(int enable) {
  pthread_jit_write_protect_np(enable);
}

#pragma clang diagnostic pop
#endif''',
'''V8_BASE_EXPORT void SetJitWriteProtected(int enable) {
  pthread_jit_write_protect_np(enable);
}

#pragma clang diagnostic pop
#endif
#if V8_HAS_PTHREAD_JIT_WRITE_PROTECT && defined(V8_OS_IOS)
// Real iOS arm64 (A9/A10) enforces W^X even for dynamic-codesigning processes:
// pthread_jit_write_protect_np is a no-op and an RWX request is silently
// downgraded to RW. So flip each registered code range RW<->RX via mprotect.
// There are SEVERAL such ranges: the JS code range (registered in code-range.cc)
// and every committed WASM code region (registered in wasm-code-manager.cc) --
// WASM has its own code space that the single JS range does not cover, so a
// one-range flip leaves WASM pages RW and their jump table faults on execute.
// Nesting is tracked thread-locally: only the outermost write scope may flip.
// Run node --predictable --single-threaded so the process-wide flip has no W^X
// race with a background compiler thread.
namespace {
struct JitRange {
  void* base;
  size_t size;
};
constexpr int kMaxJitRanges = 256;
JitRange g_jit_ranges[kMaxJitRanges];
int g_jit_range_count = 0;
thread_local int g_jit_write_nesting = 0;
}  // namespace
V8_BASE_EXPORT void RegisterJitRange(void* base, size_t size) {
  if (base == nullptr || size == 0) return;
  for (int i = 0; i < g_jit_range_count; i++) {
    if (g_jit_ranges[i].base == base) {
      g_jit_ranges[i].size = size;
      return;
    }
  }
  if (g_jit_range_count < kMaxJitRanges) {
    g_jit_ranges[g_jit_range_count].base = base;
    g_jit_ranges[g_jit_range_count].size = size;
    g_jit_range_count++;
  }
}
V8_BASE_EXPORT void SetJitWriteProtected(int enable) {
  if (enable == 0) {
    if (++g_jit_write_nesting > 1) return;  // nested: already writable
  } else {
    if (g_jit_write_nesting == 0) return;   // already executable
    if (--g_jit_write_nesting > 0) return;  // outer scope still writable
  }
  int prot = enable ? (PROT_READ | PROT_EXEC) : (PROT_READ | PROT_WRITE);
  for (int i = 0; i < g_jit_range_count; i++) {
    // Best-effort: a registered range can be unmapped during isolate/heap
    // teardown while still listed here, after which mprotect fails harmlessly
    // (observed on-device: a CHECK_EQ abort in Heap::TearDown *after* the script
    // ran fine). The flip is proven to succeed for live ranges during operation,
    // so on failure just drop the now-freed range instead of aborting.
    if (mprotect(g_jit_ranges[i].base, g_jit_ranges[i].size, prot) != 0) {
      g_jit_ranges[i] = g_jit_ranges[--g_jit_range_count];
      i--;
    }
  }
}
#endif''')

# (D0) code-range.cc: pull in platform.h so ::v8::base::RegisterJitRange is
# declared (allocation.h, already included, does not transitively provide it).
patch("deps/v8/src/heap/code-range.cc",
'''#include "src/utils/allocation.h"''',
'''#include "src/utils/allocation.h"
#include "src/base/platform/platform.h"''')

cr = "deps/v8/src/heap/code-range.cc"
if "params.page_initialization_mode =" in read(cr):
    # V8 14.6 (Node 26): code pages are recommitted with madvise-only on Darwin,
    # which assumes MAP_JIT gave them RWX. On iOS that leaves them PROT_NONE.
    # Switch to SetPermissions-on-allocation so the RWX request is downgraded
    # to RW by iOS, then register the region for the W^X flip.
    patch(cr,
'''    params.permissions = PageAllocator::Permission::kNoAccessWillJitLater;
    params.page_initialization_mode =
        base::PageInitializationMode::kRecommitOnly;
    params.page_freeing_mode = base::PageFreeingMode::kDiscard;
  }''',
'''#if defined(V8_OS_IOS)
    // No APRR/MAP_JIT on iOS devices: RecommitPages() only madvises, so code
    // pages would stay PROT_NONE. Commit them on allocation instead; the RWX
    // request is silently downgraded to RW, which our mprotect W^X scope then
    // flips RW<->RX over the registered code range.
    params.permissions = PageAllocator::Permission::kNoAccess;
    params.page_initialization_mode =
        base::PageInitializationMode::kAllocatedPagesCanBeUninitialized;
    params.page_freeing_mode = base::PageFreeingMode::kDiscard;
#else
    params.permissions = PageAllocator::Permission::kNoAccessWillJitLater;
    params.page_initialization_mode =
        base::PageInitializationMode::kRecommitOnly;
    params.page_freeing_mode = base::PageFreeingMode::kDiscard;
#endif
  }''')
    patch(cr,
'''#endif  // !defined(V8_OS_WIN)

  return true;
}''',
'''#endif  // !defined(V8_OS_WIN)

#if defined(V8_OS_IOS)
  // JS code range: register the bounded allocatable region so the outermost
  // RwxMemoryWriteScope can flip it RW<->RX with mprotect.
  ::v8::base::RegisterJitRange(
      reinterpret_cast<void*>(page_allocator_->begin()),
      page_allocator_->size());
#endif
  return true;
}''')
    print("fixup: code-range.cc commits code pages RW on iOS and registers JS code range (V8 14.6)")
else:
    # V8 12.4 (Node 22): skip the macOS-only global RWX code-range setup and
    # register the bounded region instead. Committed code pages start RW.
    patch(cr,
'''  if (V8_HEAP_USE_PTHREAD_JIT_WRITE_PROTECT &&
      params.jit == JitPermission::kMapAsJittable) {''',
'''#if !defined(V8_OS_IOS)
  if (V8_HEAP_USE_PTHREAD_JIT_WRITE_PROTECT &&
      params.jit == JitPermission::kMapAsJittable) {''')
    patch(cr,
'''    if (!params.page_allocator->DiscardSystemPages(base, size)) return false;
  }
  return true;
}''',
'''    if (!params.page_allocator->DiscardSystemPages(base, size)) return false;
  }
#else
  ::v8::base::RegisterJitRange(
      reinterpret_cast<void*>(page_allocator_->begin()),
      page_allocator_->size());
#endif
  return true;
}''')
    print("fixup: code-range.cc registers JS code range for W^X flip (V8 12.4)")

# (E) WASM has its OWN code space (separate from the JS code range), committed
# via WasmCodeManager::Commit. On iOS that RWX request is silently downgraded
# to RW (or, in V8 14.6, not applied at all because RecommitPages only madvises),
# so WASM code would never become executable -> its jump table faults on the
# first call. Fix: commit the WASM region RW and register it with the same
# mprotect W^X flip the JS code range uses.
wm = "deps/v8/src/wasm/wasm-code-manager.cc"
if 'TRACE_HEAP("Setting rwx permissions' in read(wm):
    patch(wm,
'''  TRACE_HEAP("Setting rwx permissions for 0x%" PRIxPTR ":0x%" PRIxPTR "\\n",
             region.begin(), region.end());
  bool success = GetPageAllocator()->RecommitPages(
      reinterpret_cast<void*>(region.begin()), region.size(),
      PageAllocator::kReadWriteExecute);''',
'''  TRACE_HEAP("Setting rwx permissions for 0x%" PRIxPTR ":0x%" PRIxPTR "\\n",
             region.begin(), region.end());
#if defined(V8_OS_IOS)
  // No MAP_JIT: RecommitPages() only madvises (it assumes MAP_JIT pages are
  // already RWX), leaving these pages PROT_NONE. Commit RW instead and register
  // the region with the same mprotect W^X flip the JS code range uses.
  bool success = SetPermissions(GetPageAllocator(), region.begin(),
                                region.size(), PageAllocator::kReadWrite);
  if (success) {
    ::v8::base::RegisterJitRange(reinterpret_cast<void*>(region.begin()),
                                 region.size());
  }
#else
  bool success = GetPageAllocator()->RecommitPages(
      reinterpret_cast<void*>(region.begin()), region.size(),
      PageAllocator::kReadWriteExecute);
#endif''')
    print("fixup: wasm-code-manager.cc commits WASM code RW and registers WASM ranges (V8 14.6)")
else:
    patch(wm,
'''  // Allocate with RWX permissions; this will be restricted via PKU if
  // available and enabled.
  PageAllocator::Permission permission = PageAllocator::kReadWriteExecute;''',
'''  // Allocate with RWX permissions; this will be restricted via PKU if
  // available and enabled.
#if defined(V8_OS_IOS)
  // iOS enforces W^X even for dynamic-codesigning processes: an RWX request is
  // silently downgraded to RW, so WASM code would never become executable.
  // Commit RW and register the region (below) with the same mprotect W^X flip
  // the JS code range uses.
  PageAllocator::Permission permission = PageAllocator::kReadWrite;
#else
  PageAllocator::Permission permission = PageAllocator::kReadWriteExecute;
#endif''')
    patch(wm,
'''    success = SetPermissions(GetPlatformPageAllocator(), region.begin(),
                             region.size(), permission);
  }

  if (V8_UNLIKELY(!success)) {''',
'''    success = SetPermissions(GetPlatformPageAllocator(), region.begin(),
                             region.size(), permission);
#if defined(V8_OS_IOS)
    if (success) {
      ::v8::base::RegisterJitRange(reinterpret_cast<void*>(region.begin()),
                                   region.size());
    }
#endif
  }

  if (V8_UNLIKELY(!success)) {''')
    print("fixup: wasm-code-manager.cc commits WASM code RW and registers WASM ranges (V8 12.4)")

print("fixup: iOS full-JIT via mprotect W^X (multi-range flip; JS code range + WASM code regions; build_config/platform.h/platform-darwin/code-range/wasm-code-manager)")
PY

# --- c-ares ---
# Node's cares.gyp uses config/darwin for both mac and ios, but the iOS SDK does NOT
# ship <sys/random.h> (it has arc4random_buf instead). Undef the header macro so
# ares_rand.c falls back to arc4random_buf (HAVE_ARC4RANDOM_BUF is already defined).
if grep -q '#define HAVE_SYS_RANDOM_H 1' deps/cares/config/darwin/ares_config.h; then
  sed -i.bak 's|#define HAVE_SYS_RANDOM_H 1|/* undef HAVE_SYS_RANDOM_H (iOS SDK lacks it) */|' \
    deps/cares/config/darwin/ares_config.h
  echo "fixup: c-ares HAVE_SYS_RANDOM_H undef'd"
fi

echo "ios-source-fixups: done"
