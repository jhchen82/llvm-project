; RUN: llc -mtriple=aarch64-linux-gnu -O2 -verify-machineinstrs < %s | FileCheck %s --check-prefixes=CHECK,ENABLE
; RUN: llc -mtriple=aarch64-linux-gnu -O2 -verify-machineinstrs -shrink-wrap-ignore-noreturn=false < %s | FileCheck %s --check-prefixes=CHECK,DISABLE

declare i32 @fast_helper(i32)
declare i32 @slow_work(i32)
declare void @abort() noreturn
declare void @llvm.trap()
@g = external global i32

; Fast path tail-calls without frame setup; slow path sets up frame and
; branches to a non-returning abort() on error.
; CHECK-LABEL: shrink_wrap_with_cold_abort:
; ENABLE: // %bb.0:
; ENABLE: cbz {{w[0-9]+}}, [[FAST:\.LBB[0-9_]+]]
; ENABLE: str x30, [sp, #-16]!
; ENABLE: .cfi_remember_state
; ENABLE: bl slow_work
; ENABLE: ldr x30, [sp], #16
; ENABLE: ret
; ENABLE: [[FAST]]:
; ENABLE: b fast_helper
; ENABLE: .cfi_restore_state
; ENABLE-NEXT: bl abort
;
; DISABLE: // %bb.0:
; DISABLE-NEXT: str x30, [sp, #-16]!
define i32 @shrink_wrap_with_cold_abort(i32 %flag, i32 %x) uwtable {
entry:
  %cmp = icmp eq i32 %flag, 0
  br i1 %cmp, label %fast, label %slow

fast:
  %r1 = tail call i32 @fast_helper(i32 %x)
  ret i32 %r1

slow:
  %r2 = call i32 @slow_work(i32 %x)
  %bad = icmp slt i32 %r2, 0
  br i1 %bad, label %fail, label %ok

ok:
  ret i32 %r2

fail:
  call void @abort()
  unreachable
}

; When entry itself can branch directly to the same non-returning abort() block,
; Save cannot be pushed past entry without leaving a dirty/clean CFA mismatch.
; CHECK-LABEL: no_shrink_wrap_shared_noreturn:
; ENABLE: // %bb.0:
; ENABLE-NEXT: str x30, [sp, #-16]!
define i32 @no_shrink_wrap_shared_noreturn(i32 %flag, i32 %x) uwtable {
entry:
  %is_neg = icmp slt i32 %flag, 0
  br i1 %is_neg, label %fail, label %check_zero

check_zero:
  %is_zero = icmp eq i32 %flag, 0
  br i1 %is_zero, label %fast, label %slow

fast:
  %r1 = tail call i32 @fast_helper(i32 %x)
  ret i32 %r1

slow:
  %r2 = call i32 @slow_work(i32 %x)
  %bad = icmp slt i32 %r2, 0
  br i1 %bad, label %fail, label %ok

ok:
  ret i32 %r2

fail:
  call void @abort()
  unreachable
}

; When every path from entry reaches the slow block (no clean bypass return),
; do not move the prologue into the post-dominating block.
; CHECK-LABEL: no_shrink_wrap_no_bypass:
; ENABLE: // %bb.0:
; ENABLE-NEXT: str x30, [sp, #-16]!
define i32 @no_shrink_wrap_no_bypass(i32 %flag, i32 %x) uwtable {
entry:
  %cmp = icmp eq i32 %flag, 0
  br i1 %cmp, label %side, label %slow

side:
  %y = add i32 %x, 1
  br label %slow

slow:
  %v = phi i32 [ %x, %entry ], [ %y, %side ]
  %r = call i32 @slow_work(i32 %v)
  %bad = icmp slt i32 %r, 0
  br i1 %bad, label %fail, label %ok

ok:
  ret i32 %r

fail:
  call void @abort()
  unreachable
}

; When CleanRegion contains a clean non-returning trap block, bail out so
; post-PEI BranchFolding cannot tail-merge clean and framed traps into a block
; with incompatible DWARF CFI states.
; CHECK-LABEL: no_shrink_wrap_clean_and_framed_trap:
; ENABLE: // %bb.0:
; ENABLE-NEXT: stp x30, x19, [sp, #-16]!
define i32 @no_shrink_wrap_clean_and_framed_trap(i32 %flag, i32 %x, i32 %y) uwtable {
entry:
  %c1 = icmp eq i32 %flag, 0
  br i1 %c1, label %fast, label %check2

fast:
  %r = add i32 %x, 1
  ret i32 %r

check2:
  %c2 = icmp eq i32 %flag, 1
  br i1 %c2, label %trap_clean, label %slow

trap_clean:
  store volatile i32 1, ptr @g
  store volatile i32 2, ptr @g
  store volatile i32 3, ptr @g
  call void @llvm.trap()
  unreachable

slow:
  %s1 = add i32 %y, 7
  %r1 = call i32 @slow_work(i32 %s1)
  %c3 = icmp eq i32 %y, 0
  br i1 %c3, label %trap_frame, label %ok

trap_frame:
  store volatile i32 9, ptr @g
  store volatile i32 2, ptr @g
  store volatile i32 3, ptr @g
  call void @llvm.trap()
  unreachable

ok:
  %r2 = add i32 %r1, %y
  ret i32 %r2
}

; When multiple distinct return blocks are reachable from Save, bail out.
; CHECK-LABEL: no_shrink_wrap_multi_return:
; ENABLE: // %bb.0:
; ENABLE-NEXT: str x30, [sp, #-16]!
define i32 @no_shrink_wrap_multi_return(i32 %flag, i32 %x) uwtable {
entry:
  %cmp = icmp eq i32 %flag, 0
  br i1 %cmp, label %fast, label %slow

fast:
  %r1 = tail call i32 @fast_helper(i32 %x)
  ret i32 %r1

slow:
  %r2 = call i32 @slow_work(i32 %x)
  switch i32 %r2, label %ok1 [
    i32 -1, label %fail
    i32 0, label %ok2
  ]

ok1:
  %a = add i32 %r2, 5
  ret i32 %a

ok2:
  %b = tail call i32 @fast_helper(i32 %r2)
  ret i32 %b

fail:
  call void @abort()
  unreachable
}
