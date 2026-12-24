; RUN: llc -mtriple=aarch64-apple-ios -O2 -global-isel -stop-after=ir-translator -verify-machineinstrs < %s | FileCheck %s --check-prefix=DARWIN
; RUN: llc -mtriple=aarch64-apple-ios -O2 -verify-machineinstrs < %s | FileCheck %s --check-prefix=DARWIN-SDAG
; RUN: llc -mtriple=aarch64-linux-android35 -O2 -global-isel -stop-after=ir-translator -verify-machineinstrs < %s | FileCheck %s --check-prefix=ANDROID

declare void @use_buf(ptr, i32)

; Verify both GlobalISel IRTranslator and SelectionDAG lower a sunk stack
; protector cleanly (RPOT visits dominating SaveBB before dominated checked
; return blocks even when slow_ret precedes slow in IR layout order; Darwin
; uses SPDescriptor while Android uses IR thread.pointer).
; DARWIN-LABEL: name: gisel_checked_ret_before_savebb
; DARWIN: stackProtector: '%stack.{{[0-9]+}}.StackGuardSlot'
; DARWIN: bb.1.entry:
; DARWIN-NOT: LOAD_STACK_GUARD
; DARWIN: bb.{{[0-9]+}}.common.ret.ssp:
; DARWIN: LOAD_STACK_GUARD
; DARWIN: bb.{{[0-9]+}}.slow:
; DARWIN: LOAD_STACK_GUARD
;
; DARWIN-SDAG-LABEL: _gisel_checked_ret_before_savebb:
; DARWIN-SDAG: ; %bb.0:
; DARWIN-SDAG-NOT: ___stack_chk_guard
; DARWIN-SDAG: cbz w0, [[DFAST:LBB[0-9_]+]]
; DARWIN-SDAG: ___stack_chk_guard
; DARWIN-SDAG: bl _use_buf
; DARWIN-SDAG: [[DFAST]]:
; DARWIN-SDAG-NOT: ___stack_chk_guard
; DARWIN-SDAG: {{^[[:space:]]+}}ret
;
; ANDROID-LABEL: name: gisel_checked_ret_before_savebb
; ANDROID: stackProtector: '%stack.{{[0-9]+}}.StackGuardSlot'
; ANDROID: bb.1.entry:
; ANDROID-NOT: @llvm.thread.pointer
; ANDROID: bb.{{[0-9]+}}.common.ret.ssp:
; ANDROID: @llvm.thread.pointer
; ANDROID: bb.{{[0-9]+}}.slow:
; ANDROID: @llvm.thread.pointer
; ANDROID: G_STORE {{.*}} :: (volatile store (p0) into %stack.{{[0-9]+}}.StackGuardSlot)
define i32 @gisel_checked_ret_before_savebb(i32 %flag, i32 %x) sspstrong {
entry:
  %buf = alloca [64 x i8], align 1
  %cmp = icmp eq i32 %flag, 0
  br i1 %cmp, label %fast, label %slow

slow_ret:
  %v = load i8, ptr %buf, align 1
  %r2 = zext i8 %v to i32
  ret i32 %r2

fast:
  %r1 = add i32 %x, 1
  ret i32 %r1

slow:
  call void @use_buf(ptr nonnull %buf, i32 %x)
  br label %slow_ret
}
