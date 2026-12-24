; RUN: llc -mtriple=x86_64-linux-gnu -O2 -verify-machineinstrs -verify-cfiinstrs < %s | FileCheck %s --check-prefixes=CHECK,SINK
; RUN: llc -mtriple=x86_64-linux-gnu -O2 -verify-machineinstrs -verify-cfiinstrs -stack-protector-sinking=false < %s | FileCheck %s --check-prefixes=CHECK,NOSINK
; RUN: llc -mtriple=x86_64-linux-gnu -O2 -fast-isel -verify-machineinstrs < %s | FileCheck %s --check-prefix=FASTISEL
; RUN: llc -mtriple=x86_64-linux-gnu -O0 -verify-machineinstrs < %s | FileCheck %s --check-prefix=O0

declare void @use_buf(ptr, i32)

; CHECK-LABEL: sink_shared_return_sspstrong:
; SINK: # %bb.0:
; SINK-NOT: %fs:40
; SINK: testl %edi, %edi
; SINK-NEXT: je [[FAST:\.LBB[0-9_]+]]
; SINK: movq %fs:40,
; SINK: callq use_buf@PLT
; SINK: [[FAST]]:
; SINK-NOT: %fs:40
; SINK: retq
; SINK: callq __stack_chk_fail@PLT
;
; NOSINK: # %bb.0:
; NOSINK: subq ${{[0-9]+}}, %rsp
; NOSINK: movq %fs:40,
;
; FASTISEL-LABEL: sink_shared_return_sspstrong:
; FASTISEL: # %bb.0:
; FASTISEL-NOT: %fs:40
; FASTISEL: je
; FASTISEL: movq %fs:40,
; FASTISEL: callq __stack_chk_fail@PLT
;
; O0-LABEL: sink_shared_return_sspstrong:
; O0: # %bb.0:
; O0: movq %fs:40,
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

; CHECK-LABEL: no_sink_sspreq:
; SINK: # %bb.0:
; SINK: subq ${{[0-9]+}}, %rsp
; SINK: movq %fs:40,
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

; Never sink under plain ssp (-fstack-protector).
; CHECK-LABEL: no_sink_plain_ssp:
; SINK: # %bb.0:
; SINK: subq ${{[0-9]+}}, %rsp
; SINK: movq %fs:40,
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

; Never sink into an irreducible cycle whose idom is entry.
; CHECK-LABEL: no_sink_irreducible_cycle_entry:
; SINK: # %bb.0:
; SINK: movq %fs:40,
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
