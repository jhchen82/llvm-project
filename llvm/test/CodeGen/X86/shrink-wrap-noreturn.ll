; RUN: llc -mtriple=x86_64-linux-gnu -O2 -verify-machineinstrs -verify-cfiinstrs < %s | FileCheck %s --check-prefixes=CHECK,ENABLE
; RUN: llc -mtriple=x86_64-linux-gnu -O2 -verify-machineinstrs -verify-cfiinstrs -shrink-wrap-ignore-noreturn=false < %s | FileCheck %s --check-prefixes=CHECK,DISABLE

declare i32 @slow_work(i32)
declare void @abort() noreturn
declare void @llvm.trap()
@g = external global i32

; CHECK-LABEL: shrink_wrap_with_cold_abort:
; ENABLE: # %bb.0:
; ENABLE-NEXT: testl %edi, %edi
; ENABLE-NEXT: je [[FAST:\.LBB[0-9_]+]]
; ENABLE: pushq %rax
; ENABLE-NEXT: .cfi_def_cfa_offset 16
; ENABLE: callq slow_work@PLT
; ENABLE: popq %rcx
; ENABLE: retq
; ENABLE: [[FAST]]:
; ENABLE-NOT: popq
; ENABLE: retq
; ENABLE: .cfi_def_cfa_offset 16
; ENABLE-NEXT: callq abort@PLT
;
; DISABLE: # %bb.0:
; DISABLE-NEXT: pushq %rax
define i32 @shrink_wrap_with_cold_abort(i32 %flag, i32 %x) uwtable {
entry:
  %cmp = icmp eq i32 %flag, 0
  br i1 %cmp, label %fast, label %slow

fast:
  %r1 = add i32 %x, 1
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

; Shared abort reachable directly from entry must not shrink-wrap past entry.
; CHECK-LABEL: no_shrink_wrap_shared_noreturn:
; ENABLE: # %bb.0:
; ENABLE-NEXT: pushq %rax
define i32 @no_shrink_wrap_shared_noreturn(i32 %flag, i32 %x) uwtable {
entry:
  %is_neg = icmp slt i32 %flag, 0
  br i1 %is_neg, label %fail, label %check_zero

check_zero:
  %is_zero = icmp eq i32 %flag, 0
  br i1 %is_zero, label %fast, label %slow

fast:
  %r1 = add i32 %x, 1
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

; Verify CSR spill/restore CFI on slow path and trailing abort() under
; -verify-cfiinstrs.
; CHECK-LABEL: shrink_wrap_with_csr_and_abort:
; ENABLE: # %bb.0:
; ENABLE-NEXT: testl %edi, %edi
; ENABLE-NEXT: je [[CSRFAST:\.LBB[0-9_]+]]
; ENABLE: pushq %rbx
; ENABLE-NEXT: .cfi_def_cfa_offset 16
; ENABLE-NEXT: .cfi_offset %rbx, -16
; ENABLE: callq slow_work@PLT
; ENABLE: popq %rbx
; ENABLE: retq
; ENABLE: [[CSRFAST]]:
; ENABLE-NOT: popq
; ENABLE: retq
; ENABLE: .cfi_def_cfa_offset 16
; ENABLE: .cfi_offset %rbx, -16
; ENABLE: callq abort@PLT
;
; DISABLE: # %bb.0:
; DISABLE-NEXT: pushq %rbx
define i32 @shrink_wrap_with_csr_and_abort(i32 %flag, i32 %x, i32 %y) uwtable {
entry:
  %cmp = icmp eq i32 %flag, 0
  br i1 %cmp, label %fast, label %slow

fast:
  %r1 = add i32 %x, 1
  ret i32 %r1

slow:
  %r2 = call i32 @slow_work(i32 %y)
  %bad = icmp slt i32 %r2, 0
  br i1 %bad, label %fail, label %ok

ok:
  %sum = add i32 %r2, %y
  ret i32 %sum

fail:
  call void @abort()
  unreachable
}

; Clean non-returning trap in CleanRegion must prevent shrink-wrapping so
; post-PEI BranchFolding cannot merge clean and framed traps across incompatible
; CFA/CSR states.
; CHECK-LABEL: no_shrink_wrap_clean_and_framed_trap:
; ENABLE: # %bb.0:
; ENABLE-NEXT: pushq %rbx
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
