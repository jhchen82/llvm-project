; RUN: llc -mtriple=aarch64-linux-gnu -mattr=+sve < %s | FileCheck %s --check-prefixes=CHECK,SVE
; RUN: llc -mtriple=aarch64-linux-gnu < %s | FileCheck %s --check-prefixes=CHECK,NEON

; Verify that 64-bit constant vectors whose packed i64 value materializes in a
; single GPR move/logical immediate avoid SVE index / streaming-SVE lowering
; when all transitive uses are simple non-nontemporal stores, matching Armv8-A
; GPR mov + stp pairing while preserving NEON MOVI + FPR stp pairing.

define void @store_v2i32_2_0_with_gpr(ptr %p, i64 %x) {
; CHECK-LABEL: store_v2i32_2_0_with_gpr:
; CHECK:       // %bb.0:
; CHECK-NEXT:    mov w8, #2
; CHECK-NEXT:    stp x1, x8, [x0]
; CHECK-NEXT:    ret
  store i64 %x, ptr %p, align 8
  %p1 = getelementptr inbounds i8, ptr %p, i64 8
  store <2 x i32> <i32 2, i32 0>, ptr %p1, align 8
  ret void
}

define void @store_v2i32_0_1_with_gpr(ptr %p, i64 %x) {
; CHECK-LABEL: store_v2i32_0_1_with_gpr:
; CHECK:       // %bb.0:
; CHECK-NEXT:    mov x8, #4294967296
; CHECK-NEXT:    stp x1, x8, [x0]
; CHECK-NEXT:    ret
  store i64 %x, ptr %p, align 8
  %p1 = getelementptr inbounds i8, ptr %p, i64 8
  store <2 x i32> <i32 0, i32 1>, ptr %p1, align 8
  ret void
}

; Legal f16 with poison lane (non-splat) exercises pack64BitConstBuildVector
; handling ISD::POISON via isUndef().
define void @store_v4f16_poison_with_gpr(ptr %p, i64 %x) #2 {
; CHECK-LABEL: store_v4f16_poison_with_gpr:
; CHECK:       // %bb.0:
; CHECK-NEXT:    mov w8, #15360
; CHECK-NEXT:    stp x1, x8, [x0]
; CHECK-NEXT:    ret
  store i64 %x, ptr %p, align 8
  %p1 = getelementptr inbounds i8, ptr %p, i64 8
  store <4 x half> <half 0xH3C00, half poison, half 0xH0000, half 0xH0000>, ptr %p1, align 8
  ret void
}

define void @store_v2f32_1_0_with_gpr(ptr %p, i64 %x) {
; CHECK-LABEL: store_v2f32_1_0_with_gpr:
; CHECK:       // %bb.0:
; CHECK-NEXT:    mov w8, #1065353216
; CHECK-NEXT:    stp x1, x8, [x0]
; CHECK-NEXT:    ret
  store i64 %x, ptr %p, align 8
  %p1 = getelementptr inbounds i8, ptr %p, i64 8
  store <2 x float> <float 1.0, float 0.0>, ptr %p1, align 8
  ret void
}

; MOVI-encodable <-1, 0> avoids SVE index and preserves FPR stp d0, d1 pairing.
define void @store_v2i32_m1_0_with_fpr(ptr %p, double %d) {
; CHECK-LABEL: store_v2i32_m1_0_with_fpr:
; CHECK:       // %bb.0:
; CHECK-NEXT:    movi d1, #0x000000ffffffff
; CHECK-NEXT:    stp d0, d1, [x0]
; CHECK-NEXT:    ret
  store double %d, ptr %p, align 8
  %p1 = getelementptr inbounds i8, ptr %p, i64 8
  store <2 x i32> <i32 -1, i32 0>, ptr %p1, align 8
  ret void
}

define void @store_v2i32_2_0_multiuse(ptr %p1, ptr %p2, i64 %x) {
; CHECK-LABEL: store_v2i32_2_0_multiuse:
; CHECK:       // %bb.0:
; CHECK-NEXT:    mov w8, #2
; CHECK-NEXT:    stp x2, x8, [x0]
; CHECK-NEXT:    stp x2, x8, [x1]
; CHECK-NEXT:    ret
  store i64 %x, ptr %p1, align 8
  %q1 = getelementptr inbounds i8, ptr %p1, i64 8
  store <2 x i32> <i32 2, i32 0>, ptr %q1, align 8
  store i64 %x, ptr %p2, align 8
  %q2 = getelementptr inbounds i8, ptr %p2, i64 8
  store <2 x i32> <i32 2, i32 0>, ptr %q2, align 8
  ret void
}

; Transitive BITCAST users still fold to GPR stp.
define void @store_v2i32_2_0_bitcast_chain(ptr %p, i64 %x) {
; CHECK-LABEL: store_v2i32_2_0_bitcast_chain:
; CHECK:       // %bb.0:
; CHECK-NEXT:    mov w8, #2
; CHECK-NEXT:    stp x1, x8, [x0]
; CHECK-NEXT:    ret
  store i64 %x, ptr %p, align 8
  %p1 = getelementptr inbounds i8, ptr %p, i64 8
  %bc = bitcast <2 x i32> <i32 2, i32 0> to <4 x i16>
  store <4 x i16> %bc, ptr %p1, align 8
  ret void
}

; Non-store vector users must keep SVE index.
define <2 x i32> @non_store_user_keeps_index(ptr %p) {
; SVE-LABEL: non_store_user_keeps_index:
; SVE:       // %bb.0:
; SVE-NEXT:    index z0.s, #2, #-2
; SVE-NEXT:    str d0, [x0]
; SVE-NEXT:    ret
;
; NEON-LABEL: non_store_user_keeps_index:
; NEON:       // %bb.0:
; NEON-NEXT:    mov w8, #2
; NEON-NEXT:    fmov d0, x8
; NEON-NEXT:    str x8, [x0]
; NEON-NEXT:    ret
  store <2 x i32> <i32 2, i32 0>, ptr %p, align 8
  ret <2 x i32> <i32 2, i32 0>
}

; Two-instruction i64 immediates (<1, 2>) keep SVE index on standalone stores.
define void @two_insn_imm_keeps_index(ptr %p) {
; SVE-LABEL: two_insn_imm_keeps_index:
; SVE:       // %bb.0:
; SVE-NEXT:    index z0.s, #1, #1
; SVE-NEXT:    str d0, [x0]
; SVE-NEXT:    ret
;
; NEON-LABEL: two_insn_imm_keeps_index:
; NEON:       // %bb.0:
; NEON-NEXT:    mov x8, #1
; NEON-NEXT:    movk x8, #2, lsl #32
; NEON-NEXT:    str x8, [x0]
; NEON-NEXT:    ret
  store <2 x i32> <i32 1, i32 2>, ptr %p, align 8
  ret void
}

; Volatile stores must not bypass SVE index.
define void @volatile_store_keeps_index(ptr %p) {
; SVE-LABEL: volatile_store_keeps_index:
; SVE:       // %bb.0:
; SVE-NEXT:    index z0.s, #2, #-2
; SVE-NEXT:    str d0, [x0]
; SVE-NEXT:    ret
;
; NEON-LABEL: volatile_store_keeps_index:
; NEON:       // %bb.0:
; NEON-NEXT:    mov w8, #2
; NEON-NEXT:    str x8, [x0]
; NEON-NEXT:    ret
  store volatile <2 x i32> <i32 2, i32 0>, ptr %p, align 8
  ret void
}

; Non-temporal stores must not fold.
define void @nontemporal_store_keeps_index(ptr %p) {
; SVE-LABEL: nontemporal_store_keeps_index:
; SVE:       // %bb.0:
; SVE-NEXT:    index z0.s, #2, #-2
; SVE-NEXT:    mov v0.d[1], v0.d[0]
; SVE-NEXT:    mov d1, v0.d[1]
; SVE-NEXT:    stnp d0, d1, [x0]
; SVE-NEXT:    ret
;
; NEON-LABEL: nontemporal_store_keeps_index:
; NEON:       // %bb.0:
; NEON-NEXT:    mov w8, #2
; NEON-NEXT:    lsr x9, x8, #32
; NEON-NEXT:    stnp w8, w9, [x0]
; NEON-NEXT:    stnp w8, w9, [x0, #8]
; NEON-NEXT:    ret
  store <2 x i32> <i32 2, i32 0>, ptr %p, align 8, !nontemporal !0
  %p1 = getelementptr inbounds i8, ptr %p, i64 8
  store <2 x i32> <i32 2, i32 0>, ptr %p1, align 8, !nontemporal !0
  ret void
}

; Strict alignment (< 8 bytes) must not fold into an unaligned i64 store.
define void @strict_align_keeps_index(ptr %p) #0 {
; SVE-LABEL: strict_align_keeps_index:
; SVE:       // %bb.0:
; SVE-NEXT:    index z0.s, #2, #-2
; SVE-NEXT:    st1 { v0.2s }, [x0]
; SVE-NEXT:    ret
;
; NEON-LABEL: strict_align_keeps_index:
; NEON:       // %bb.0:
; NEON-NEXT:    mov w8, #2
; NEON-NEXT:    fmov d0, x8
; NEON-NEXT:    st1 { v0.2s }, [x0]
; NEON-NEXT:    ret
  store <2 x i32> <i32 2, i32 0>, ptr %p, align 4
  ret void
}

; Streaming SVE mode without NEON lowers simple 64-bit int and FP stores to GPR.
define void @streaming_sve_store_v2i32_2_0(ptr %p, i64 %x) #1 {
; CHECK-LABEL: streaming_sve_store_v2i32_2_0:
; CHECK:       // %bb.0:
; CHECK-NEXT:    mov w8, #2
; CHECK-NEXT:    stp x1, x8, [x0]
; CHECK-NEXT:    ret
  store i64 %x, ptr %p, align 8
  %p1 = getelementptr inbounds i8, ptr %p, i64 8
  store <2 x i32> <i32 2, i32 0>, ptr %p1, align 8
  ret void
}

define void @streaming_sve_store_v2f32_1_0(ptr %p, i64 %x) #1 {
; CHECK-LABEL: streaming_sve_store_v2f32_1_0:
; CHECK:       // %bb.0:
; CHECK-NEXT:    mov w8, #1065353216
; CHECK-NEXT:    stp x1, x8, [x0]
; CHECK-NEXT:    ret
  store i64 %x, ptr %p, align 8
  %p1 = getelementptr inbounds i8, ptr %p, i64 8
  store <2 x float> <float 1.0, float 0.0>, ptr %p1, align 8
  ret void
}

; 128-bit vectors must keep SVE index.
define void @store_v4i32_keeps_index(ptr %p) {
; SVE-LABEL: store_v4i32_keeps_index:
; SVE:       // %bb.0:
; SVE-NEXT:    index z0.s, #0, #1
; SVE-NEXT:    str q0, [x0]
; SVE-NEXT:    ret
;
; NEON-LABEL: store_v4i32_keeps_index:
; NEON:       // %bb.0:
; NEON-NEXT:    adrp x8, .LCPI{{[0-9]+}}_0
; NEON-NEXT:    ldr q0, [x8, :lo12:.LCPI{{[0-9]+}}_0]
; NEON-NEXT:    str q0, [x0]
; NEON-NEXT:    ret
  store <4 x i32> <i32 0, i32 1, i32 2, i32 3>, ptr %p, align 16
  ret void
}

attributes #0 = { "target-features"="+strict-align" }
attributes #1 = { "aarch64_pstate_sm_enabled" "target-features"="+sme,+sve" }
attributes #2 = { "target-features"="+fullfp16" }
!0 = !{i32 1}
