; Test that SampleProfileLoader disables -fprofile-sample-accurate and
; SymbolList cold-marking when a non-probe DWARF sample profile matches
; fewer than 10% of the defined debug-bearing functions in a module (with
; >= 10 defined functions), preventing stale profiles from demoting the
; remaining 90%+ of functions to cold (function_entry_count 0 / -Os /
; .text.unlikely). Also verify that __attribute__((nodebug)) functions
; without a DISubprogram are excluded from the DefinedFuncs denominator.

; RUN: split-file %s %t
; RUN: opt < %t/stale.ll -passes=sample-profile -sample-profile-file=%t/stale.prof -profile-sample-accurate -pass-remarks=sample-profile -S 2>%t/stale.remarks | FileCheck %s --check-prefix=STALE
; RUN: FileCheck %s --check-prefix=REMARK < %t/stale.remarks
; RUN: opt < %t/fresh.ll -passes=sample-profile -sample-profile-file=%t/fresh.prof -profile-sample-accurate -S | FileCheck %s --check-prefix=FRESH

; REMARK: DWARF AutoFDO profile matched only 1 of 11 functions (<10%); suppressing profile-sample-accurate cold forcing for unmatched functions

; In the stale (<10% match: 1/11) case, matched_func gets its hot entry count,
; while unmatched functions get unknown (-1) entry count instead of cold (0).
; STALE: define i32 @matched_func(i32 %x) {{.*}}!prof ![[HOT_PROF:[0-9]+]]
; STALE: define i32 @unmatched_1(i32 %x) {{.*}}!prof ![[UNK_PROF:[0-9]+]]
; STALE: ![[HOT_PROF]] = !{!"function_entry_count", i64 501}
; STALE: ![[UNK_PROF]] = !{!"function_entry_count", i64 -1}

; In the fresh (>=10% match: 2/11 = 18.2%) case, -profile-sample-accurate remains
; active and marks unmatched functions with function_entry_count 0.
; FRESH: define i32 @matched_func(i32 %x) {{.*}}!prof ![[FRESH_HOT:[0-9]+]]
; FRESH: define i32 @unmatched_1(i32 %x) {{.*}}!prof ![[FRESH_ZERO:[0-9]+]]
; FRESH: ![[FRESH_HOT]] = !{!"function_entry_count", i64 501}
; FRESH: ![[FRESH_ZERO]] = !{!"function_entry_count", i64 0}

;--- stale.prof
matched_func:10000:500
 1: 500
old_renamed_func_a:8000:400
 1: 400
old_renamed_func_b:6000:300
 1: 300
old_renamed_func_c:4000:200
 1: 200
old_renamed_func_d:2000:100
 1: 100

;--- fresh.prof
matched_func:10000:500
 1: 500
unmatched_2:8000:400
 1: 400
old_renamed_func_a:6000:300
 1: 300
old_renamed_func_b:4000:200
 1: 200
old_renamed_func_c:2000:100
 1: 100

;--- stale.ll
define i32 @matched_func(i32 %x) #0 !dbg !4 {
entry:
  %add = add nsw i32 %x, 1, !dbg !8
  ret i32 %add, !dbg !8
}

define i32 @unmatched_1(i32 %x) #0 !dbg !9 {
entry:
  %add = add nsw i32 %x, 2, !dbg !10
  ret i32 %add, !dbg !10
}

define i32 @unmatched_2(i32 %x) #0 !dbg !11 {
entry:
  %add = add nsw i32 %x, 3, !dbg !12
  ret i32 %add, !dbg !12
}

define i32 @unmatched_3(i32 %x) #0 !dbg !13 {
entry:
  %add = add nsw i32 %x, 4, !dbg !14
  ret i32 %add, !dbg !14
}

define i32 @unmatched_4(i32 %x) #0 !dbg !15 {
entry:
  %add = add nsw i32 %x, 5, !dbg !16
  ret i32 %add, !dbg !16
}

define i32 @unmatched_5(i32 %x) #0 !dbg !17 {
entry:
  %add = add nsw i32 %x, 6, !dbg !18
  ret i32 %add, !dbg !18
}

define i32 @unmatched_6(i32 %x) #0 !dbg !19 {
entry:
  %add = add nsw i32 %x, 7, !dbg !20
  ret i32 %add, !dbg !20
}

define i32 @unmatched_7(i32 %x) #0 !dbg !21 {
entry:
  %add = add nsw i32 %x, 8, !dbg !22
  ret i32 %add, !dbg !22
}

define i32 @unmatched_8(i32 %x) #0 !dbg !23 {
entry:
  %add = add nsw i32 %x, 9, !dbg !24
  ret i32 %add, !dbg !24
}

define i32 @unmatched_9(i32 %x) #0 !dbg !25 {
entry:
  %add = add nsw i32 %x, 10, !dbg !26
  ret i32 %add, !dbg !26
}

define i32 @unmatched_10(i32 %x) #0 !dbg !27 {
entry:
  %add = add nsw i32 %x, 11, !dbg !28
  ret i32 %add, !dbg !28
}

define i32 @nodebug_helper(i32 %x) #0 {
entry:
  %add = add nsw i32 %x, 42
  ret i32 %add
}

attributes #0 = { nounwind uwtable "use-sample-profile" }

!llvm.dbg.cu = !{!0}
!llvm.module.flags = !{!2, !3}

!0 = distinct !DICompileUnit(language: DW_LANG_C_plus_plus, file: !1, isOptimized: true, runtimeVersion: 0, emissionKind: FullDebug)
!1 = !DIFile(filename: "test.cc", directory: ".")
!2 = !{i32 2, !"Dwarf Version", i32 4}
!3 = !{i32 2, !"Debug Info Version", i32 3}
!4 = distinct !DISubprogram(name: "matched_func", scope: !1, file: !1, line: 10, type: !5, scopeLine: 10, spFlags: DISPFlagDefinition, unit: !0)
!5 = !DISubroutineType(types: !6)
!6 = !{null}
!8 = !DILocation(line: 11, column: 3, scope: !4)
!9 = distinct !DISubprogram(name: "unmatched_1", scope: !1, file: !1, line: 20, type: !5, scopeLine: 20, spFlags: DISPFlagDefinition, unit: !0)
!10 = !DILocation(line: 21, column: 3, scope: !9)
!11 = distinct !DISubprogram(name: "unmatched_2", scope: !1, file: !1, line: 30, type: !5, scopeLine: 30, spFlags: DISPFlagDefinition, unit: !0)
!12 = !DILocation(line: 31, column: 3, scope: !11)
!13 = distinct !DISubprogram(name: "unmatched_3", scope: !1, file: !1, line: 40, type: !5, scopeLine: 40, spFlags: DISPFlagDefinition, unit: !0)
!14 = !DILocation(line: 41, column: 3, scope: !13)
!15 = distinct !DISubprogram(name: "unmatched_4", scope: !1, file: !1, line: 50, type: !5, scopeLine: 50, spFlags: DISPFlagDefinition, unit: !0)
!16 = !DILocation(line: 51, column: 3, scope: !15)
!17 = distinct !DISubprogram(name: "unmatched_5", scope: !1, file: !1, line: 60, type: !5, scopeLine: 60, spFlags: DISPFlagDefinition, unit: !0)
!18 = !DILocation(line: 61, column: 3, scope: !17)
!19 = distinct !DISubprogram(name: "unmatched_6", scope: !1, file: !1, line: 70, type: !5, scopeLine: 70, spFlags: DISPFlagDefinition, unit: !0)
!20 = !DILocation(line: 71, column: 3, scope: !19)
!21 = distinct !DISubprogram(name: "unmatched_7", scope: !1, file: !1, line: 80, type: !5, scopeLine: 80, spFlags: DISPFlagDefinition, unit: !0)
!22 = !DILocation(line: 81, column: 3, scope: !21)
!23 = distinct !DISubprogram(name: "unmatched_8", scope: !1, file: !1, line: 90, type: !5, scopeLine: 90, spFlags: DISPFlagDefinition, unit: !0)
!24 = !DILocation(line: 91, column: 3, scope: !23)
!25 = distinct !DISubprogram(name: "unmatched_9", scope: !1, file: !1, line: 100, type: !5, scopeLine: 100, spFlags: DISPFlagDefinition, unit: !0)
!26 = !DILocation(line: 101, column: 3, scope: !25)
!27 = distinct !DISubprogram(name: "unmatched_10", scope: !1, file: !1, line: 110, type: !5, scopeLine: 110, spFlags: DISPFlagDefinition, unit: !0)
!28 = !DILocation(line: 111, column: 3, scope: !27)

;--- fresh.ll
define i32 @matched_func(i32 %x) #0 !dbg !4 {
entry:
  %add = add nsw i32 %x, 1, !dbg !8
  ret i32 %add, !dbg !8
}

define i32 @unmatched_1(i32 %x) #0 !dbg !9 {
entry:
  %add = add nsw i32 %x, 2, !dbg !10
  ret i32 %add, !dbg !10
}

define i32 @unmatched_2(i32 %x) #0 !dbg !11 {
entry:
  %add = add nsw i32 %x, 3, !dbg !12
  ret i32 %add, !dbg !12
}

define i32 @unmatched_3(i32 %x) #0 !dbg !13 {
entry:
  %add = add nsw i32 %x, 4, !dbg !14
  ret i32 %add, !dbg !14
}

define i32 @unmatched_4(i32 %x) #0 !dbg !15 {
entry:
  %add = add nsw i32 %x, 5, !dbg !16
  ret i32 %add, !dbg !16
}

define i32 @unmatched_5(i32 %x) #0 !dbg !17 {
entry:
  %add = add nsw i32 %x, 6, !dbg !18
  ret i32 %add, !dbg !18
}

define i32 @unmatched_6(i32 %x) #0 !dbg !19 {
entry:
  %add = add nsw i32 %x, 7, !dbg !20
  ret i32 %add, !dbg !20
}

define i32 @unmatched_7(i32 %x) #0 !dbg !21 {
entry:
  %add = add nsw i32 %x, 8, !dbg !22
  ret i32 %add, !dbg !22
}

define i32 @unmatched_8(i32 %x) #0 !dbg !23 {
entry:
  %add = add nsw i32 %x, 9, !dbg !24
  ret i32 %add, !dbg !24
}

define i32 @unmatched_9(i32 %x) #0 !dbg !25 {
entry:
  %add = add nsw i32 %x, 10, !dbg !26
  ret i32 %add, !dbg !26
}

define i32 @unmatched_10(i32 %x) #0 !dbg !27 {
entry:
  %add = add nsw i32 %x, 11, !dbg !28
  ret i32 %add, !dbg !28
}

attributes #0 = { nounwind uwtable "use-sample-profile" }

!llvm.dbg.cu = !{!0}
!llvm.module.flags = !{!2, !3}

!0 = distinct !DICompileUnit(language: DW_LANG_C_plus_plus, file: !1, isOptimized: true, runtimeVersion: 0, emissionKind: FullDebug)
!1 = !DIFile(filename: "test.cc", directory: ".")
!2 = !{i32 2, !"Dwarf Version", i32 4}
!3 = !{i32 2, !"Debug Info Version", i32 3}
!4 = distinct !DISubprogram(name: "matched_func", scope: !1, file: !1, line: 10, type: !5, scopeLine: 10, spFlags: DISPFlagDefinition, unit: !0)
!5 = !DISubroutineType(types: !6)
!6 = !{null}
!8 = !DILocation(line: 11, column: 3, scope: !4)
!9 = distinct !DISubprogram(name: "unmatched_1", scope: !1, file: !1, line: 20, type: !5, scopeLine: 20, spFlags: DISPFlagDefinition, unit: !0)
!10 = !DILocation(line: 21, column: 3, scope: !9)
!11 = distinct !DISubprogram(name: "unmatched_2", scope: !1, file: !1, line: 30, type: !5, scopeLine: 30, spFlags: DISPFlagDefinition, unit: !0)
!12 = !DILocation(line: 31, column: 3, scope: !11)
!13 = distinct !DISubprogram(name: "unmatched_3", scope: !1, file: !1, line: 40, type: !5, scopeLine: 40, spFlags: DISPFlagDefinition, unit: !0)
!14 = !DILocation(line: 41, column: 3, scope: !13)
!15 = distinct !DISubprogram(name: "unmatched_4", scope: !1, file: !1, line: 50, type: !5, scopeLine: 50, spFlags: DISPFlagDefinition, unit: !0)
!16 = !DILocation(line: 51, column: 3, scope: !15)
!17 = distinct !DISubprogram(name: "unmatched_5", scope: !1, file: !1, line: 60, type: !5, scopeLine: 60, spFlags: DISPFlagDefinition, unit: !0)
!18 = !DILocation(line: 61, column: 3, scope: !17)
!19 = distinct !DISubprogram(name: "unmatched_6", scope: !1, file: !1, line: 70, type: !5, scopeLine: 70, spFlags: DISPFlagDefinition, unit: !0)
!20 = !DILocation(line: 71, column: 3, scope: !19)
!21 = distinct !DISubprogram(name: "unmatched_7", scope: !1, file: !1, line: 80, type: !5, scopeLine: 80, spFlags: DISPFlagDefinition, unit: !0)
!22 = !DILocation(line: 81, column: 3, scope: !21)
!23 = distinct !DISubprogram(name: "unmatched_8", scope: !1, file: !1, line: 90, type: !5, scopeLine: 90, spFlags: DISPFlagDefinition, unit: !0)
!24 = !DILocation(line: 91, column: 3, scope: !23)
!25 = distinct !DISubprogram(name: "unmatched_9", scope: !1, file: !1, line: 100, type: !5, scopeLine: 100, spFlags: DISPFlagDefinition, unit: !0)
!26 = !DILocation(line: 101, column: 3, scope: !25)
!27 = distinct !DISubprogram(name: "unmatched_10", scope: !1, file: !1, line: 110, type: !5, scopeLine: 110, spFlags: DISPFlagDefinition, unit: !0)
!28 = !DILocation(line: 111, column: 3, scope: !27)
