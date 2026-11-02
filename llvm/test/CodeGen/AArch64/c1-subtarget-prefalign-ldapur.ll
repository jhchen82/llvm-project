; Test that Arm C1-Pro and C1-Ultra emit 32-byte preferred function alignment
; (.prefalign 5) and avoid LDAPUR for unaligned acquire loads.

; RUN: llc < %s -mtriple=aarch64-linux-gnu -mcpu=c1-pro -O2 | FileCheck %s
; RUN: llc < %s -mtriple=aarch64-linux-gnu -mcpu=c1-ultra -O2 | FileCheck %s

; CHECK: .prefalign 5
; CHECK-LABEL: unaligned_acquire_load_avoids_ldapur:
; CHECK-NOT: {{[[:space:]]}}ldapur
; CHECK: sub [[ADDR:x[0-9]+]], x0, #4
; CHECK-NEXT: ldapr w0, [[[ADDR]]]
define i32 @unaligned_acquire_load_avoids_ldapur(ptr %p) {
entry:
  %gep = getelementptr inbounds i8, ptr %p, i64 -4
  %v = load atomic i32, ptr %gep acquire, align 4
  ret i32 %v
}
