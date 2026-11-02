; Test that EarlyIfConversion does not flatten multi-cycle diamonds into a
; loop-carried PHI recurrence chain (e.g., strtol overflow accumulation).

; RUN: llc -mtriple=aarch64-linux-gnu -mcpu=c1-pro -O2 < %s | FileCheck %s

declare { i64, i1 } @llvm.smul.with.overflow.i64(i64, i64)
declare { i64, i1 } @llvm.sadd.with.overflow.i64(i64, i64)

; CHECK-LABEL: loop_carried_recurrence_no_ifcvt:
; Verify the loop body preserves conditional branching for the overflow path
; rather than chaining multiple csel instructions into the acc recurrence.
; CHECK: smulh
; CHECK-NOT: csel {{x[0-9]+}}, {{x[0-9]+}}, {{x[0-9]+}}, vs
; CHECK: ret
define i64 @loop_carried_recurrence_no_ifcvt(ptr nocapture readonly %s, i64 %base) {
entry:
  br label %loop

loop:
  %p = phi ptr [ %s, %entry ], [ %p.next, %loop.latch ]
  %acc = phi i64 [ 0, %entry ], [ %acc.next, %loop.latch ]
  %c = load i8, ptr %p, align 1
  %cmp = icmp eq i8 %c, 0
  br i1 %cmp, label %exit, label %digit

digit:
  %d = zext i8 %c to i64
  %mul = call { i64, i1 } @llvm.smul.with.overflow.i64(i64 %acc, i64 %base)
  %mul.val = extractvalue { i64, i1 } %mul, 0
  %mul.ovf = extractvalue { i64, i1 } %mul, 1
  br i1 %mul.ovf, label %ovf, label %add.step, !prof !0

add.step:
  %add = call { i64, i1 } @llvm.sadd.with.overflow.i64(i64 %mul.val, i64 %d)
  %add.val = extractvalue { i64, i1 } %add, 0
  %add.ovf = extractvalue { i64, i1 } %add, 1
  br i1 %add.ovf, label %ovf, label %no.ovf, !prof !0

no.ovf:
  br label %loop.latch

ovf:
  br label %loop.latch

loop.latch:
  %acc.next = phi i64 [ 9223372036854775807, %ovf ], [ %add.val, %no.ovf ]
  %p.next = getelementptr inbounds i8, ptr %p, i64 1
  br label %loop

exit:
  ret i64 %acc
}

!0 = !{!"branch_weights", i32 1000, i32 1000}
