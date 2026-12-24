; RUN: llc -mtriple=aarch64-linux-android35 -O2 -verify-machineinstrs < %s | FileCheck %s --check-prefixes=CHECK,SINK
; RUN: llc -mtriple=aarch64-linux-android35 -O2 -verify-machineinstrs -stack-protector-sinking=false < %s | FileCheck %s --check-prefixes=CHECK,NOSINK

declare void @use_buf(ptr, i32)
declare void @side_effect(i32)
declare ptr @llvm.addressofreturnaddress()

; Shared return block is split so fast path skips stack guard load/store/check.
; CHECK-LABEL: sink_shared_return_sspstrong:
; SINK: // %bb.0:
; SINK-NOT: TPIDR_EL0
; SINK: cbz w0, [[FAST:\.LBB[0-9_]+]]
; SINK: mrs {{x[0-9]+}}, TPIDR_EL0
; SINK: bl use_buf
; SINK: cmp {{x[0-9]+}}, {{x[0-9]+}}
; SINK: [[FAST]]:
; SINK-NOT: TPIDR_EL0
; SINK-NOT: cmp
; SINK: add w0, w1, #1
; SINK-NOT: __stack_chk_fail
; SINK: {{^[[:space:]]+}}ret
;
; NOSINK: // %bb.0:
; NOSINK: mrs {{x[0-9]+}}, TPIDR_EL0
; NOSINK: cbz w0,
define i32 @sink_shared_return_sspstrong(i32 %flag, i32 %x) sspstrong uwtable {
entry:
  %buf = alloca [64 x i8], align 1
  %cmp = icmp eq i32 %flag, 0
  br i1 %cmp, label %fast, label %slow

fast:
  %r1 = add i32 %x, 1
  br label %retblk

slow:
  call void @use_buf(ptr nonnull %buf, i32 %x)
  %v = load i8, ptr %buf, align 1
  %r2 = zext i8 %v to i32
  br label %retblk

retblk:
  %res = phi i32 [ %r1, %fast ], [ %r2, %slow ]
  ret i32 %res
}

; When protected alloca is used inside a cold loop, SaveBB is lifted to the
; loop preheader so guard setup runs once rather than every iteration.
; CHECK-LABEL: sink_loop_use_lifted_to_preheader:
; SINK: // %bb.0:
; SINK-NOT: TPIDR_EL0
; SINK: cbz w0, [[LFAST:\.LBB[0-9_]+]]
; SINK: mrs {{x[0-9]+}}, TPIDR_EL0
; SINK: // =>This Inner Loop Header: Depth=1
; SINK-NOT: TPIDR_EL0
; SINK: bl use_buf
; SINK: [[LFAST]]:
; SINK-NOT: TPIDR_EL0
; SINK: {{^[[:space:]]+}}ret
define i32 @sink_loop_use_lifted_to_preheader(i32 %n) sspstrong uwtable {
entry:
  %buf = alloca [64 x i8], align 1
  %cmp = icmp eq i32 %n, 0
  br i1 %cmp, label %fast, label %preheader

fast:
  ret i32 0

preheader:
  br label %loop

loop:
  %i = phi i32 [ 0, %preheader ], [ %inc, %loop ]
  call void @use_buf(ptr nonnull %buf, i32 %i)
  %inc = add i32 %i, 1
  %done = icmp eq i32 %inc, %n
  br i1 %done, label %exit, label %loop

exit:
  %v = load i8, ptr %buf, align 1
  %r = zext i8 %v to i32
  ret i32 %r
}

; Never sink under sspreq (-fstack-protector-all).
; CHECK-LABEL: no_sink_sspreq:
; SINK: // %bb.0:
; SINK: mrs {{x[0-9]+}}, TPIDR_EL0
; SINK: cbz w0,
define i32 @no_sink_sspreq(i32 %flag, i32 %x) sspreq uwtable {
entry:
  %buf = alloca [64 x i8], align 1
  %cmp = icmp eq i32 %flag, 0
  br i1 %cmp, label %fast, label %slow

fast:
  %r1 = add i32 %x, 1
  ret i32 %r1

slow:
  call void @use_buf(ptr nonnull %buf, i32 %x)
  %v = load i8, ptr %buf, align 1
  %r2 = zext i8 %v to i32
  ret i32 %r2
}

; Never split shared return blocks under optsize (-Os).
; CHECK-LABEL: no_sink_optsize_shared_ret:
; SINK: // %bb.0:
; SINK: mrs {{x[0-9]+}}, TPIDR_EL0
; SINK: cbz w0,
define i32 @no_sink_optsize_shared_ret(i32 %flag, i32 %x) sspstrong optsize uwtable {
entry:
  %buf = alloca [64 x i8], align 1
  %cmp = icmp eq i32 %flag, 0
  br i1 %cmp, label %fast, label %slow

fast:
  %r1 = add i32 %x, 1
  br label %retblk

slow:
  call void @use_buf(ptr nonnull %buf, i32 %x)
  %v = load i8, ptr %buf, align 1
  %r2 = zext i8 %v to i32
  br label %retblk

retblk:
  %res = phi i32 [ %r1, %fast ], [ %r2, %slow ]
  ret i32 %res
}

; Never sink when dirty and clean paths merge in a non-return block before ret.
; CHECK-LABEL: no_sink_merged_before_ret:
; SINK: // %bb.0:
; SINK: mrs {{x[0-9]+}}, TPIDR_EL0
; SINK: cbz w0,
define i32 @no_sink_merged_before_ret(i32 %flag, i32 %x) sspstrong uwtable {
entry:
  %buf = alloca [64 x i8], align 1
  %cmp = icmp eq i32 %flag, 0
  br i1 %cmp, label %fast, label %slow

fast:
  %r1 = add i32 %x, 1
  br label %merge

slow:
  call void @use_buf(ptr nonnull %buf, i32 %x)
  %v = load i8, ptr %buf, align 1
  %r2 = zext i8 %v to i32
  br label %merge

merge:
  %m = phi i32 [ %r1, %fast ], [ %r2, %slow ]
  call void @side_effect(i32 %m)
  %c2 = icmp sgt i32 %m, 0
  br i1 %c2, label %ret1, label %ret2

ret1:
  %o1 = add i32 %m, 7
  ret i32 %o1

ret2:
  ret i32 %m
}

; Never sink when the function contains a dynamic alloca.
; CHECK-LABEL: no_sink_dynamic_alloca:
; SINK: // %bb.0:
; SINK: mrs {{x[0-9]+}}, TPIDR_EL0
define i32 @no_sink_dynamic_alloca(i32 %flag, i32 %n) sspstrong uwtable {
entry:
  %cmp = icmp eq i32 %flag, 0
  br i1 %cmp, label %fast, label %slow

fast:
  ret i32 1

slow:
  %dyn = alloca i8, i32 %n, align 1
  call void @use_buf(ptr nonnull %dyn, i32 %n)
  %v = load i8, ptr %dyn, align 1
  %r = zext i8 %v to i32
  ret i32 %r
}

; Never sink under plain ssp (-fstack-protector), where Layout omits small
; buffers and address-taken locals.
; CHECK-LABEL: no_sink_plain_ssp:
; SINK: // %bb.0:
; SINK: mrs {{x[0-9]+}}, TPIDR_EL0
define i32 @no_sink_plain_ssp(i32 %flag, i32 %x) ssp uwtable {
entry:
  %buf = alloca [64 x i8], align 1
  %cmp = icmp eq i32 %flag, 0
  br i1 %cmp, label %fast, label %slow

fast:
  %r1 = add i32 %x, 1
  ret i32 %r1

slow:
  call void @use_buf(ptr nonnull %buf, i32 %x)
  %v = load i8, ptr %buf, align 1
  %r2 = zext i8 %v to i32
  ret i32 %r2
}

; Never sink into an irreducible cycle whose idom is entry (re-executing
; @llvm.stackprotector on a subsequent iteration would overwrite a corrupted
; stack canary).
; CHECK-LABEL: no_sink_irreducible_cycle_entry:
; SINK: // %bb.0:
; SINK: mrs {{x[0-9]+}}, TPIDR_EL0
define i32 @no_sink_irreducible_cycle_entry(i32 %mode, i32 %n) sspstrong uwtable {
entry:
  %buf = alloca [64 x i8], align 1
  switch i32 %mode, label %fast [
    i32 1, label %L1
    i32 2, label %L2
  ]

fast:
  ret i32 0

L1:
  %j = phi i32 [ %n, %entry ], [ %dec, %L2 ]
  br label %L2

L2:
  %i = phi i32 [ %n, %entry ], [ %j, %L1 ]
  call void @use_buf(ptr nonnull %buf, i32 %i)
  %dec = sub i32 %i, 1
  %again = icmp sgt i32 %dec, 0
  br i1 %again, label %L1, label %slow_ret

slow_ret:
  %v = load i8, ptr %buf, align 1
  %r = zext i8 %v to i32
  ret i32 %r
}

; When an irreducible cycle is dominated by a non-entry block C, lift SaveBB to
; C so @llvm.stackprotector executes once before the cycle while fast skips it.
; CHECK-LABEL: sink_irreducible_cycle_lifted_to_idom:
; SINK: // %bb.0:
; SINK-NOT: TPIDR_EL0
; SINK: cbz w0, [[IFAST:\.LBB[0-9_]+]]
; SINK: mrs {{x[0-9]+}}, TPIDR_EL0
; SINK: bl use_buf
; SINK: [[IFAST]]:
; SINK-NOT: TPIDR_EL0
; SINK: {{^[[:space:]]+}}ret
define i32 @sink_irreducible_cycle_lifted_to_idom(i32 %flag, i32 %sub, i32 %n) sspstrong uwtable {
entry:
  %buf = alloca [64 x i8], align 1
  %cmp = icmp eq i32 %flag, 0
  br i1 %cmp, label %fast, label %C

fast:
  ret i32 0

C:
  %c2 = icmp eq i32 %sub, 0
  br i1 %c2, label %E, label %D

E:
  %j = phi i32 [ %n, %C ], [ %dec, %D ]
  br label %D

D:
  %i = phi i32 [ %n, %C ], [ %j, %E ]
  call void @use_buf(ptr nonnull %buf, i32 %i)
  %dec = sub i32 %i, 1
  %again = icmp sgt i32 %dec, 0
  br i1 %again, label %E, label %slow_ret

slow_ret:
  %v = load i8, ptr %buf, align 1
  %r = zext i8 %v to i32
  ret i32 %r
}

; Never sink when a frame/return-address intrinsic is present.
; CHECK-LABEL: no_sink_addressofreturnaddress:
; SINK: // %bb.0:
; SINK: mrs {{x[0-9]+}}, TPIDR_EL0
define i32 @no_sink_addressofreturnaddress(i32 %flag, i32 %x) sspstrong uwtable {
entry:
  %buf = alloca [64 x i8], align 1
  %cmp = icmp eq i32 %flag, 0
  br i1 %cmp, label %fast, label %slow

fast:
  %ra = call ptr @llvm.addressofreturnaddress()
  %v0 = load i8, ptr %ra, align 1
  %r1 = zext i8 %v0 to i32
  ret i32 %r1

slow:
  call void @use_buf(ptr nonnull %buf, i32 %x)
  %v = load i8, ptr %buf, align 1
  %r2 = zext i8 %v to i32
  ret i32 %r2
}
