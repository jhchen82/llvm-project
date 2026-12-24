; Verify RAGreedy does not let a cold callee-saved register copy hint pull a
; CSR into a clean entry block and defeat shrink-wrapping for locally computed
; values (as opposed to incoming ABI arguments).
; RUN: llc -verify-machineinstrs -mtriple=x86_64-unknown-linux-gnu < %s | FileCheck %s

%struct.Slot = type { i64, i64, i32, i32 }

declare i64 @slow_resolve_1(ptr, i64, i64)
declare i64 @slow_resolve_2(ptr, i64, i64, i64)
declare i64 @fast_call(ptr)

; Positive test: %slot is computed in %entry and used across calls in the cold
; %slow path. Avoiding the cold CSR hint keeps %entry CSR-free so ShrinkWrap
; sinks all pushes/pops into %slow.
define i64 @computed_slot_cold_slowpath(ptr %table, i64 %key, i64 %ctx, i64 %tag, i64 %aux, i32 %expected_gen) nounwind {
; CHECK-LABEL: computed_slot_cold_slowpath:
; CHECK:       # %bb.0: # %entry
; CHECK-NOT:   pushq
; CHECK:       retq
; CHECK:       .LBB0_3: # %slow
; CHECK:       pushq
entry:
  %idx = and i64 %key, 255
  %slot = getelementptr inbounds %struct.Slot, ptr %table, i64 %idx
  %k = load i64, ptr %slot, align 8
  %cmp.k = icmp eq i64 %k, %key
  br i1 %cmp.k, label %check_gen, label %slow, !prof !0

check_gen:
  %gen.ptr = getelementptr inbounds %struct.Slot, ptr %slot, i64 0, i32 2
  %gen = load i32, ptr %gen.ptr, align 8
  %cmp.g = icmp eq i32 %gen, %expected_gen
  br i1 %cmp.g, label %fast_hit, label %slow, !prof !0

fast_hit:
  %val.ptr = getelementptr inbounds %struct.Slot, ptr %slot, i64 0, i32 1
  %val = load i64, ptr %val.ptr, align 8
  ret i64 %val

slow:
  %v1 = call i64 @slow_resolve_1(ptr %slot, i64 %key, i64 %ctx)
  %v2 = call i64 @slow_resolve_2(ptr %slot, i64 %v1, i64 %tag, i64 %aux)
  %x1 = xor i64 %v2, %key
  %s1 = add i64 %tag, %aux
  %eg = zext i32 %expected_gen to i64
  %s2 = add i64 %s1, %eg
  %v3 = call i64 @slow_resolve_2(ptr %slot, i64 %x1, i64 %ctx, i64 %s2)
  %res = xor i64 %v1, %v3
  %val.ptr2 = getelementptr inbounds %struct.Slot, ptr %slot, i64 0, i32 1
  store i64 %res, ptr %val.ptr2, align 8
  %gen.ptr2 = getelementptr inbounds %struct.Slot, ptr %slot, i64 0, i32 2
  store i32 %expected_gen, ptr %gen.ptr2, align 8
  ret i64 %res
}

; Negative test: both successors of %entry make non-tail calls, so the nearest
; common dominator of prologue-requiring blocks is %entry itself and
; shrink-wrapping cannot move the prologue out of %entry.
define i64 @both_paths_call_no_shrinkwrap(ptr %table, i64 %key, i64 %ctx) nounwind {
; CHECK-LABEL: both_paths_call_no_shrinkwrap:
; CHECK:       # %bb.0: # %entry
; CHECK-NOT:   # %bb.
; CHECK-NOT:   retq
; CHECK:       pushq
entry:
  %idx = and i64 %key, 255
  %slot = getelementptr inbounds %struct.Slot, ptr %table, i64 %idx
  %k = load i64, ptr %slot, align 8
  %cmp = icmp eq i64 %k, %key
  br i1 %cmp, label %fast, label %slow, !prof !0

fast:
  %r1 = call i64 @fast_call(ptr %slot)
  %r2 = add i64 %r1, %key
  ret i64 %r2

slow:
  %v1 = call i64 @slow_resolve_1(ptr %slot, i64 %key, i64 %ctx)
  %v2 = call i64 @slow_resolve_2(ptr %slot, i64 %v1, i64 %key, i64 %ctx)
  ret i64 %v2
}

!0 = !{!"branch_weights", i32 2000, i32 1}
