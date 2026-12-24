//===- StackProtector.cpp - Stack Protector Insertion ---------------------===//
//
// Part of the LLVM Project, under the Apache License v2.0 with LLVM Exceptions.
// See https://llvm.org/LICENSE.txt for license information.
// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
//
//===----------------------------------------------------------------------===//
//
// This pass inserts stack protectors into functions which need them. A variable
// with a random value in it is stored onto the stack before the local variables
// are allocated. Upon exiting the block, the stored value is checked. If it's
// changed, then there was some sort of violation and the program aborts.
//
//===----------------------------------------------------------------------===//

#include "llvm/CodeGen/StackProtector.h"
#include "CodeGenOptions.h"
#include "llvm/ADT/SmallPtrSet.h"
#include "llvm/ADT/SmallVector.h"
#include "llvm/ADT/Statistic.h"
#include "llvm/Analysis/BranchProbabilityInfo.h"
#include "llvm/Analysis/MemoryLocation.h"
#include "llvm/Analysis/OptimizationRemarkEmitter.h"
#include "llvm/CodeGen/Analysis.h"
#include "llvm/CodeGen/Passes.h"
#include "llvm/CodeGen/TargetLowering.h"
#include "llvm/CodeGen/TargetPassConfig.h"
#include "llvm/CodeGen/TargetSubtargetInfo.h"
#include "llvm/IR/Attributes.h"
#include "llvm/IR/BasicBlock.h"
#include "llvm/IR/Constants.h"
#include "llvm/IR/DataLayout.h"
#include "llvm/IR/DerivedTypes.h"
#include "llvm/IR/Dominators.h"
#include "llvm/IR/EHPersonalities.h"
#include "llvm/IR/Function.h"
#include "llvm/IR/IRBuilder.h"
#include "llvm/IR/Instruction.h"
#include "llvm/IR/Instructions.h"
#include "llvm/IR/IntrinsicInst.h"
#include "llvm/IR/Intrinsics.h"
#include "llvm/IR/MDBuilder.h"
#include "llvm/IR/Module.h"
#include "llvm/IR/Type.h"
#include "llvm/IR/User.h"
#include "llvm/InitializePasses.h"
#include "llvm/Pass.h"
#include "llvm/Support/Casting.h"
#include "llvm/Target/TargetMachine.h"
#include "llvm/Target/TargetOptions.h"
#include "llvm/Transforms/Utils/BasicBlockUtils.h"
#include "llvm/Transforms/Utils/Cloning.h"
#include "llvm/Transforms/Utils/ValueMapper.h"
#include <optional>

using namespace llvm;

#define DEBUG_TYPE "stack-protector"

STATISTIC(NumFunProtected, "Number of functions protected");
STATISTIC(NumFunSunk,
          "Number of functions with sunk stack protector prologue");
STATISTIC(NumRetSplit,
          "Number of shared return blocks split for stack protector sinking");
STATISTIC(NumAddrTaken, "Number of local variables that have their address"
                        " taken.");

/// InsertStackProtectors - Insert code into the prologue and epilogue of the
/// function.
///
///  - The prologue code loads and stores the stack guard onto the stack.
///  - The epilogue checks the value stored in the prologue against the original
///    value. It calls __stack_chk_fail if they differ.
static bool InsertStackProtectors(
    const TargetLowering &TLI, const LibcallLoweringInfo &Libcalls, Function *F,
    DomTreeUpdater *DTU,
    const DenseMap<const AllocaInst *, MachineFrameInfo::SSPLayoutKind> &Layout,
    bool &HasPrologue, bool &HasIRCheck, bool &SunkPrologue,
    SmallPtrSetImpl<const BasicBlock *> &CheckedBBs);

/// CreateFailBB - Create a basic block to jump to when the stack protector
/// check fails.
static BasicBlock *CreateFailBB(Function *F,
                                const LibcallLoweringInfo &Libcalls);

bool SSPLayoutInfo::shouldEmitSDCheck(const BasicBlock &BB) const {
  if (!HasPrologue || HasIRCheck || !isa<ReturnInst>(BB.getTerminator()))
    return false;
  return !SunkPrologue || CheckedBBs.contains(&BB);
}

void SSPLayoutInfo::copyToMachineFrameInfo(MachineFrameInfo &MFI) const {
  if (Layout.empty())
    return;

  for (int I = 0, E = MFI.getObjectIndexEnd(); I != E; ++I) {
    if (MFI.isDeadObjectIndex(I))
      continue;

    const AllocaInst *AI = MFI.getObjectAllocation(I);
    if (!AI)
      continue;

    SSPLayoutMap::const_iterator LI = Layout.find(AI);
    if (LI == Layout.end())
      continue;

    MFI.setObjectSSPLayout(I, LI->second);
  }
}

SSPLayoutInfo SSPLayoutAnalysis::run(Function &F,
                                     FunctionAnalysisManager &FAM) {

  SSPLayoutInfo Info;
  Info.RequireStackProtector =
      SSPLayoutAnalysis::requiresStackProtector(&F, &Info.Layout);
  return Info;
}

AnalysisKey SSPLayoutAnalysis::Key;

PreservedAnalyses StackProtectorPass::run(Function &F,
                                          FunctionAnalysisManager &FAM) {
  auto &Info = FAM.getResult<SSPLayoutAnalysis>(F);
  auto *DT = FAM.getCachedResult<DominatorTreeAnalysis>(F);
  DomTreeUpdater DTU(DT, DomTreeUpdater::UpdateStrategy::Lazy);

  if (!Info.RequireStackProtector)
    return PreservedAnalyses::all();

  // TODO(etienneb): Functions with funclets are not correctly supported now.
  // Do nothing if this is funclet-based personality.
  if (F.hasPersonalityFn()) {
    EHPersonality Personality = classifyEHPersonality(F.getPersonalityFn());
    if (isFuncletEHPersonality(Personality))
      return PreservedAnalyses::all();
  }

  auto &MAMProxy = FAM.getResult<ModuleAnalysisManagerFunctionProxy>(F);
  const ModuleLibcallLoweringInfo *LibcallLowering =
      MAMProxy.getCachedResult<LibcallLoweringModuleAnalysis>(*F.getParent());

  if (!LibcallLowering) {
    F.getContext().emitError("'" + LibcallLoweringModuleAnalysis::name() +
                             "' analysis required");
    return PreservedAnalyses::all();
  }

  const TargetSubtargetInfo *STI = TM->getSubtargetImpl(F);
  const TargetLowering *TLI = STI->getTargetLowering();
  const LibcallLoweringInfo &Libcalls =
      getLibcallLowering(*LibcallLowering, *STI);

  ++NumFunProtected;
  bool Changed = InsertStackProtectors(
      *TLI, Libcalls, &F, DT ? &DTU : nullptr, Info.Layout, Info.HasPrologue,
      Info.HasIRCheck, Info.SunkPrologue, Info.CheckedBBs);
#ifdef EXPENSIVE_CHECKS
  assert((!DT ||
          DTU.getDomTree().verify(DominatorTree::VerificationLevel::Full)) &&
         "Failed to maintain validity of domtree!");
#endif

  if (!Changed)
    return PreservedAnalyses::all();
  PreservedAnalyses PA;
  PA.preserve<SSPLayoutAnalysis>();
  PA.preserve<DominatorTreeAnalysis>();
  return PA;
}

char StackProtector::ID = 0;

StackProtector::StackProtector() : FunctionPass(ID) {}

INITIALIZE_PASS_BEGIN(StackProtector, DEBUG_TYPE,
                      "Insert stack protectors", false, true)
INITIALIZE_PASS_DEPENDENCY(LibcallLoweringInfoWrapper)
INITIALIZE_PASS_DEPENDENCY(TargetPassConfig)
INITIALIZE_PASS_DEPENDENCY(DominatorTreeWrapperPass)
INITIALIZE_PASS_END(StackProtector, DEBUG_TYPE,
                    "Insert stack protectors", false, true)

FunctionPass *llvm::createStackProtectorPass() { return new StackProtector(); }

void StackProtector::getAnalysisUsage(AnalysisUsage &AU) const {
  AU.addRequired<LibcallLoweringInfoWrapper>();
  AU.addRequired<TargetPassConfig>();
  AU.addPreserved<DominatorTreeWrapperPass>();
}

bool StackProtector::runOnFunction(Function &Fn) {
  F = &Fn;
  M = F->getParent();
  if (auto *DTWP = getAnalysisIfAvailable<DominatorTreeWrapperPass>())
    DTU.emplace(DTWP->getDomTree(), DomTreeUpdater::UpdateStrategy::Lazy);
  TM = &getAnalysis<TargetPassConfig>().getTM<TargetMachine>();
  LayoutInfo.Layout.clear();
  LayoutInfo.HasPrologue = false;
  LayoutInfo.HasIRCheck = false;
  LayoutInfo.SunkPrologue = false;
  LayoutInfo.CheckedBBs.clear();

  if (!requiresStackProtector(F, &LayoutInfo.Layout))
    return false;

  // TODO(etienneb): Functions with funclets are not correctly supported now.
  // Do nothing if this is funclet-based personality.
  if (Fn.hasPersonalityFn()) {
    EHPersonality Personality = classifyEHPersonality(Fn.getPersonalityFn());
    if (isFuncletEHPersonality(Personality))
      return false;
  }

  const TargetSubtargetInfo *Subtarget = TM->getSubtargetImpl(Fn);
  const LibcallLoweringInfo &Libcalls =
      getAnalysis<LibcallLoweringInfoWrapper>().getLibcallLowering(*M,
                                                                   *Subtarget);

  const TargetLowering *TLI = Subtarget->getTargetLowering();

  ++NumFunProtected;
  bool Changed = InsertStackProtectors(
      *TLI, Libcalls, F, DTU ? &*DTU : nullptr, LayoutInfo.Layout,
      LayoutInfo.HasPrologue, LayoutInfo.HasIRCheck, LayoutInfo.SunkPrologue,
      LayoutInfo.CheckedBBs);
#ifdef EXPENSIVE_CHECKS
  assert((!DTU ||
          DTU->getDomTree().verify(DominatorTree::VerificationLevel::Full)) &&
         "Failed to maintain validity of domtree!");
#endif
  DTU.reset();
  return Changed;
}

/// \param [out] IsLarge is set to true if a protectable array is found and
/// it is "large" ( >= ssp-buffer-size).  In the case of a structure with
/// multiple arrays, this gets set if any of them is large.
static bool ContainsProtectableArray(Type *Ty, Module *M, unsigned SSPBufferSize,
                                     bool &IsLarge, bool Strong,
                                     bool InStruct) {
  if (!Ty)
    return false;
  if (ArrayType *AT = dyn_cast<ArrayType>(Ty)) {
    if (!AT->getElementType()->isIntegerTy(8)) {
      // If we're on a non-Darwin platform or we're inside of a structure, don't
      // add stack protectors unless the array is a character array.
      // However, in strong mode any array, regardless of type and size,
      // triggers a protector.
      if (!Strong && (InStruct || !M->getTargetTriple().isOSDarwin()))
        return false;
    }

    // If an array has more than SSPBufferSize bytes of allocated space, then we
    // emit stack protectors.
    if (SSPBufferSize <= M->getDataLayout().getTypeAllocSize(AT)) {
      IsLarge = true;
      return true;
    }

    if (Strong)
      // Require a protector for all arrays in strong mode
      return true;
  }

  const StructType *ST = dyn_cast<StructType>(Ty);
  if (!ST)
    return false;

  bool NeedsProtector = false;
  for (Type *ET : ST->elements())
    if (ContainsProtectableArray(ET, M, SSPBufferSize, IsLarge, Strong, true)) {
      // If the element is a protectable array and is large (>= SSPBufferSize)
      // then we are done.  If the protectable array is not large, then
      // keep looking in case a subsequent element is a large array.
      if (IsLarge)
        return true;
      NeedsProtector = true;
    }

  return NeedsProtector;
}

/// Maximum remaining allocation size observed for a phi node, and how often
/// the allocation size has already been decreased. We only allow a limited
/// number of decreases.
struct PhiInfo {
  TypeSize AllocSize;
  unsigned NumDecreased = 0;
  static constexpr unsigned MaxNumDecreased = 3;
  PhiInfo(TypeSize AllocSize) : AllocSize(AllocSize) {}
};
using PhiMap = SmallDenseMap<const PHINode *, PhiInfo, 16>;

/// Check whether a stack allocation has its address taken.
static bool HasAddressTaken(const Instruction *AI, TypeSize AllocSize,
                            Module *M,
                            PhiMap &VisitedPHIs) {
  const DataLayout &DL = M->getDataLayout();
  for (const Instruction *I : AI->users()) {
    // If this instruction accesses memory make sure it doesn't access beyond
    // the bounds of the allocated object.
    std::optional<MemoryLocation> MemLoc = MemoryLocation::getOrNone(I);
    if (MemLoc && MemLoc->Size.hasValue() &&
        !TypeSize::isKnownGE(AllocSize, MemLoc->Size.getValue()))
      return true;
    switch (I->getOpcode()) {
    case Instruction::Store:
      if (AI == cast<StoreInst>(I)->getValueOperand())
        return true;
      break;
    case Instruction::AtomicCmpXchg:
      // cmpxchg conceptually includes both a load and store from the same
      // location. So, like store, the value being stored is what matters.
      if (AI == cast<AtomicCmpXchgInst>(I)->getNewValOperand())
        return true;
      break;
    case Instruction::AtomicRMW:
      if (AI == cast<AtomicRMWInst>(I)->getValOperand())
        return true;
      break;
    case Instruction::PtrToInt:
      if (AI == cast<PtrToIntInst>(I)->getOperand(0))
        return true;
      break;
    case Instruction::Call: {
      // Ignore intrinsics that do not become real instructions.
      // TODO: Narrow this to intrinsics that have store-like effects.
      const auto *CI = cast<CallInst>(I);
      if (!isa<PseudoProbeInst>(CI) && !CI->isLifetimeStartOrEnd())
        return true;
      break;
    }
    case Instruction::Invoke:
      return true;
    case Instruction::GetElementPtr: {
      // If the GEP offset is out-of-bounds, or is non-constant and so has to be
      // assumed to be potentially out-of-bounds, then any memory access that
      // would use it could also be out-of-bounds meaning stack protection is
      // required.
      const GetElementPtrInst *GEP = cast<GetElementPtrInst>(I);
      unsigned IndexSize = DL.getIndexTypeSizeInBits(I->getType());
      APInt Offset(IndexSize, 0);
      if (!GEP->accumulateConstantOffset(DL, Offset))
        return true;
      TypeSize OffsetSize = TypeSize::getFixed(Offset.getLimitedValue());
      if (!TypeSize::isKnownGT(AllocSize, OffsetSize))
        return true;
      // Adjust AllocSize to be the space remaining after this offset.
      // We can't subtract a fixed size from a scalable one, so in that case
      // assume the scalable value is of minimum size.
      TypeSize NewAllocSize =
          TypeSize::getFixed(AllocSize.getKnownMinValue()) - OffsetSize;
      if (HasAddressTaken(I, NewAllocSize, M, VisitedPHIs))
        return true;
      break;
    }
    case Instruction::BitCast:
    case Instruction::Select:
    case Instruction::AddrSpaceCast:
      if (HasAddressTaken(I, AllocSize, M, VisitedPHIs))
        return true;
      break;
    case Instruction::PHI: {
      // Keep track of what PHI nodes we have already visited to ensure
      // they are only visited once.
      const auto *PN = cast<PHINode>(I);
      auto [It, Inserted] = VisitedPHIs.try_emplace(PN, AllocSize);
      if (!Inserted) {
        if (TypeSize::isKnownGE(AllocSize, It->second.AllocSize))
          break;

        // Check again with smaller size.
        if (It->second.NumDecreased == PhiInfo::MaxNumDecreased)
          return true;

        It->second.AllocSize = AllocSize;
        ++It->second.NumDecreased;
      }
      if (HasAddressTaken(PN, AllocSize, M, VisitedPHIs))
        return true;
      break;
    }
    case Instruction::Load:
    case Instruction::Ret:
      // These instructions take an address operand, but have load-like or
      // other innocuous behavior that should not trigger a stack protector.
      break;
    default:
      // Conservatively return true for any instruction that takes an address
      // operand, but is not handled above.
      return true;
    }
  }
  return false;
}

/// Search for the first call to the llvm.stackprotector intrinsic and return it
/// if present.
static const CallInst *findStackProtectorIntrinsic(Function &F) {
  for (const BasicBlock &BB : F)
    for (const Instruction &I : BB)
      if (const auto *II = dyn_cast<IntrinsicInst>(&I))
        if (II->getIntrinsicID() == Intrinsic::stackprotector)
          return II;
  return nullptr;
}

/// Check whether or not this function needs a stack protector based
/// upon the stack protector level.
///
/// We use two heuristics: a standard (ssp) and strong (sspstrong).
/// The standard heuristic which will add a guard variable to functions that
/// call alloca with a either a variable size or a size >= SSPBufferSize,
/// functions with character buffers larger than SSPBufferSize, and functions
/// with aggregates containing character buffers larger than SSPBufferSize. The
/// strong heuristic will add a guard variables to functions that call alloca
/// regardless of size, functions with any buffer regardless of type and size,
/// functions with aggregates that contain any buffer regardless of type and
/// size, and functions that contain stack-based variables that have had their
/// address taken.
bool SSPLayoutAnalysis::requiresStackProtector(Function *F,
                                               SSPLayoutMap *Layout) {
  Module *M = F->getParent();
  bool Strong = false;
  bool NeedsProtector = false;

  // The set of PHI nodes visited when determining if a variable's reference has
  // been taken.  This set is maintained to ensure we don't visit the same PHI
  // node multiple times.
  PhiMap VisitedPHIs;

  unsigned SSPBufferSize = F->getFnAttributeAsParsedInteger(
      "stack-protector-buffer-size", SSPLayoutInfo::DefaultSSPBufferSize);

  if (F->hasFnAttribute(Attribute::SafeStack))
    return false;

  // We are constructing the OptimizationRemarkEmitter on the fly rather than
  // using the analysis pass to avoid building DominatorTree and LoopInfo which
  // are not available this late in the IR pipeline.
  OptimizationRemarkEmitter ORE(F);

  if (F->hasFnAttribute(Attribute::StackProtectReq)) {
    if (!Layout)
      return true;
    ORE.emit([&]() {
      return OptimizationRemark(DEBUG_TYPE, "StackProtectorRequested", F)
             << "Stack protection applied to function "
             << ore::NV("Function", F)
             << " due to a function attribute or command-line switch";
    });
    NeedsProtector = true;
    Strong = true; // Use the same heuristic as strong to determine SSPLayout
  } else if (F->hasFnAttribute(Attribute::StackProtectStrong))
    Strong = true;
  else if (!F->hasFnAttribute(Attribute::StackProtect))
    return false;

  for (const BasicBlock &BB : *F) {
    for (const Instruction &I : BB) {
      if (const AllocaInst *AI = dyn_cast<AllocaInst>(&I)) {
        if (const MDNode *MD = AI->getMetadata("stack-protector")) {
          const auto *CI = mdconst::dyn_extract<ConstantInt>(MD->getOperand(0));
          if (CI->isZero())
            continue;
        }
        if (AI->isArrayAllocation()) {
          auto RemarkBuilder = [&]() {
            return OptimizationRemark(DEBUG_TYPE, "StackProtectorAllocaOrArray",
                                      &I)
                   << "Stack protection applied to function "
                   << ore::NV("Function", F)
                   << " due to a call to alloca or use of a variable length "
                      "array";
          };
          if (const auto *CI = dyn_cast<ConstantInt>(AI->getArraySize())) {
            if (CI->getLimitedValue(SSPBufferSize) >= SSPBufferSize) {
              // A call to alloca with size >= SSPBufferSize requires
              // stack protectors.
              if (!Layout)
                return true;
              Layout->insert(
                  std::make_pair(AI, MachineFrameInfo::SSPLK_LargeArray));
              ORE.emit(RemarkBuilder);
              NeedsProtector = true;
            } else if (Strong) {
              // Require protectors for all alloca calls in strong mode.
              if (!Layout)
                return true;
              Layout->insert(
                  std::make_pair(AI, MachineFrameInfo::SSPLK_SmallArray));
              ORE.emit(RemarkBuilder);
              NeedsProtector = true;
            }
          } else {
            // A call to alloca with a variable size requires protectors.
            if (!Layout)
              return true;
            Layout->insert(
                std::make_pair(AI, MachineFrameInfo::SSPLK_LargeArray));
            ORE.emit(RemarkBuilder);
            NeedsProtector = true;
          }
          continue;
        }

        bool IsLarge = false;
        if (ContainsProtectableArray(AI->getAllocatedType(), M, SSPBufferSize,
                                     IsLarge, Strong, false)) {
          if (!Layout)
            return true;
          Layout->insert(std::make_pair(
              AI, IsLarge ? MachineFrameInfo::SSPLK_LargeArray
                          : MachineFrameInfo::SSPLK_SmallArray));
          ORE.emit([&]() {
            return OptimizationRemark(DEBUG_TYPE, "StackProtectorBuffer", &I)
                   << "Stack protection applied to function "
                   << ore::NV("Function", F)
                   << " due to a stack allocated buffer or struct containing a "
                      "buffer";
          });
          NeedsProtector = true;
          continue;
        }

        if (Strong) {
          std::optional<TypeSize> AllocSize =
              AI->getAllocationSize(M->getDataLayout());
          if (!AllocSize || HasAddressTaken(AI, *AllocSize, M, VisitedPHIs)) {
            ++NumAddrTaken;
            if (!Layout)
              return true;
            Layout->insert(std::make_pair(AI, MachineFrameInfo::SSPLK_AddrOf));
            ORE.emit([&]() {
              return OptimizationRemark(DEBUG_TYPE,
                                        "StackProtectorAddressTaken", &I)
                     << "Stack protection applied to function "
                     << ore::NV("Function", F)
                     << " due to the address of a local variable being taken";
            });
            NeedsProtector = true;
          }
        }
        // Clear any PHIs that we visited, to make sure we examine all uses of
        // any subsequent allocas that we look at.
        VisitedPHIs.clear();
      }
    }
  }

  return NeedsProtector;
}

/// Create a stack guard loading and populate whether SelectionDAG SSP is
/// supported.
static Value *getStackGuard(const TargetLoweringBase &TLI,
                            const LibcallLoweringInfo &Libcalls, Module *M,
                            IRBuilder<> &B,
                            bool *SupportsSelectionDAGSP = nullptr) {
  Value *Guard = TLI.getIRStackGuard(B, Libcalls);
  StringRef GuardMode = M->getStackProtectorGuard();
  if ((GuardMode == "tls" || GuardMode.empty()) && Guard)
    return B.CreateLoad(B.getPtrTy(), Guard, true, "StackGuard");

  // Use SelectionDAG SSP handling, since there isn't an IR guard.
  //
  // This is more or less weird, since we optionally output whether we
  // should perform a SelectionDAG SP here. The reason is that it's strictly
  // defined as !TLI->getIRStackGuard(B), where getIRStackGuard is also
  // mutating. There is no way to get this bit without mutating the IR, so
  // getting this bit has to happen in this right time.
  //
  // We could have define a new function TLI::supportsSelectionDAGSP(), but that
  // will put more burden on the backends' overriding work, especially when it
  // actually conveys the same information getIRStackGuard() already gives.
  if (SupportsSelectionDAGSP)
    *SupportsSelectionDAGSP = true;
  TLI.insertSSPDeclarations(*M, Libcalls);
  return B.CreateIntrinsic(Intrinsic::stackguard, {});
}

/// Insert code that allocates the stack guard slot in the entry block and
/// stores the stack guard onto the stack in GuardInsertBB:
///
///   entry:
///     StackGuardSlot = alloca ptr
///   GuardInsertBB:
///     StackGuard = <stack guard>
///     call void @llvm.stackprotector(StackGuard, StackGuardSlot)
///
/// Returns true if the platform/triple supports the stackprotectorcreate pseudo
/// node.
static bool CreatePrologue(Function *F, Module *M, Instruction *CheckLoc,
                           const TargetLoweringBase *TLI,
                           const LibcallLoweringInfo &Libcalls,
                           AllocaInst *&AI, BasicBlock *GuardInsertBB) {
  bool SupportsSelectionDAGSP = false;
  IRBuilder<> B(&F->getEntryBlock().front());
  PointerType *PtrTy = PointerType::getUnqual(CheckLoc->getContext());
  AI = B.CreateAlloca(PtrTy, nullptr, "StackGuardSlot");

  if (GuardInsertBB != &F->getEntryBlock()) {
    B.SetInsertPoint(GuardInsertBB, GuardInsertBB->getFirstInsertionPt());
    B.SetCurrentDebugLocation(DebugLoc());
  }
  Value *GuardSlot =
      getStackGuard(*TLI, Libcalls, M, B, &SupportsSelectionDAGSP);
  B.CreateIntrinsic(Intrinsic::stackprotector, {GuardSlot, AI});
  return SupportsSelectionDAGSP;
}

static Instruction *findCheckLoc(BasicBlock &BB, const CodeGenOptions &Opts) {
  if (Instruction *RI = dyn_cast<ReturnInst>(BB.getTerminator()))
    return RI;
  if (Opts.stack_protector_check_noreturn_call) {
    for (auto &Inst : BB) {
      if (auto *IB = dyn_cast<IntrinsicInst>(&Inst);
          IB && IB->getIntrinsicID() == Intrinsic::eh_sjlj_callsite)
        return IB;
      if (auto *CB = dyn_cast<CallBase>(&Inst))
        if (CB->doesNotReturn() && !CB->doesNotThrow())
          return CB;
    }
  }
  return nullptr;
}

/// Attempt to sink @llvm.stackprotector initialization out of the entry block
/// to the nearest common dominator (lifted out of any cycle, natural or
/// irreducible) of all uses of protected stack objects. When all protected
/// exits are dominated by SaveBB (optionally after splitting tiny shared return
/// blocks into unprotected fast returns and protected returns), returns true
/// and populates SaveBB and CheckedBBs.
static bool trySinkStackProtector(
    Function &F, const TargetLowering &TLI,
    const DenseMap<const AllocaInst *, MachineFrameInfo::SSPLayoutKind> &Layout,
    const CodeGenOptions &Opts, DomTreeUpdater *DTU, BasicBlock *&SaveBB,
    SmallPtrSetImpl<const BasicBlock *> &CheckedBBs) {
  if (!Opts.stack_protector_sinking ||
      TLI.getTargetMachine().getOptLevel() == CodeGenOptLevel::None)
    return false;
  // Restrict sinking to -fstack-protector-strong: -fstack-protector-all
  // requires entry-to-exit protection regardless of local uses, while plain
  // -fstack-protector omits small buffers and address-taken locals from Layout.
  if (!F.hasFnAttribute(Attribute::StackProtectStrong) ||
      F.hasFnAttribute(Attribute::StackProtectReq) || F.hasOptNone() ||
      F.hasMinSize() || F.callsFunctionThatReturnsTwice() ||
      F.hasPersonalityFn() || Layout.empty() || F.size() <= 1)
    return false;
  if (findStackProtectorIntrinsic(F))
    return false;

  BasicBlock *EntryBB = &F.getEntryBlock();
  SmallPtrSet<BasicBlock *, 8> MustProtectBBs;
  // Scan protected-alloca uses first so functions that touch a protected alloca
  // in EntryBB bail out immediately without scanning F or building a DomTree.
  for (const auto &[AI, Kind] : Layout) {
    (void)Kind;
    for (const Use &U : AI->uses()) {
      const auto *UserI = dyn_cast<Instruction>(U.getUser());
      if (!UserI)
        return false;
      if (isa<DbgInfoIntrinsic>(UserI))
        continue;
      if (const auto *II = dyn_cast<IntrinsicInst>(UserI))
        if (II->isLifetimeStartOrEnd() || isa<PseudoProbeInst>(II))
          continue;
      BasicBlock *UseBB = nullptr;
      if (const auto *PN = dyn_cast<PHINode>(UserI))
        UseBB = PN->getIncomingBlock(U);
      else
        UseBB = const_cast<BasicBlock *>(UserI->getParent());
      if (UseBB == EntryBB)
        return false;
      MustProtectBBs.insert(UseBB);
    }
  }

  for (BasicBlock &BB : F) {
    Instruction *Term = BB.getTerminator();
    if (isa<IndirectBrInst>(Term) || isa<CallBrInst>(Term))
      return false;
    for (Instruction &I : BB) {
      if (auto *AI = dyn_cast<AllocaInst>(&I)) {
        if (!AI->isStaticAlloca())
          return false;
      } else if (auto *CB = dyn_cast<CallBase>(&I)) {
        if (CB->isInlineAsm()) {
          if (&BB == EntryBB)
            return false;
          MustProtectBBs.insert(&BB);
        }
        if (auto *II = dyn_cast<IntrinsicInst>(CB)) {
          switch (II->getIntrinsicID()) {
          case Intrinsic::vastart:
          case Intrinsic::stacksave:
          case Intrinsic::stackrestore:
          case Intrinsic::frameaddress:
          case Intrinsic::returnaddress:
          case Intrinsic::addressofreturnaddress:
          case Intrinsic::sponentry:
          case Intrinsic::localescape:
          case Intrinsic::localrecover:
          case Intrinsic::eh_dwarf_cfa:
          case Intrinsic::eh_return_i32:
          case Intrinsic::eh_return_i64:
          case Intrinsic::eh_sjlj_setjmp:
          case Intrinsic::eh_sjlj_callsite:
          case Intrinsic::eh_sjlj_setup_dispatch:
          case Intrinsic::call_preallocated_setup:
          case Intrinsic::read_register:
          case Intrinsic::write_register:
            return false;
          default:
            break;
          }
        }
      }
    }
  }

  if (MustProtectBBs.empty())
    return false;

  std::optional<DominatorTree> LocalDT;
  DominatorTree *DT = nullptr;
  if (DTU && DTU->hasDomTree()) {
    DTU->flush();
    DT = &DTU->getDomTree();
  } else {
    LocalDT.emplace(F);
    DT = &*LocalDT;
  }

  SaveBB = nullptr;
  for (BasicBlock *BB : MustProtectBBs) {
    if (!DT->isReachableFromEntry(BB))
      continue;
    SaveBB = SaveBB ? DT->findNearestCommonDominator(SaveBB, BB) : BB;
    if (!SaveBB || SaveBB == EntryBB)
      return false;
  }
  if (!SaveBB || SaveBB == EntryBB || !DT->isReachableFromEntry(SaveBB))
    return false;

  // Lift SaveBB out of any cycle (both natural loops and irreducible cycles)
  // so @llvm.stackprotector executes at most once per function invocation and
  // cannot re-initialize a corrupted canary on a subsequent iteration.
  auto CanReachSelf = [](BasicBlock *Start) {
    SmallPtrSet<const BasicBlock *, 32> Visited;
    SmallVector<BasicBlock *, 32> Worklist;
    for (BasicBlock *Succ : successors(Start)) {
      if (Succ == Start)
        return true;
      if (Visited.insert(Succ).second)
        Worklist.push_back(Succ);
    }
    while (!Worklist.empty()) {
      BasicBlock *Cur = Worklist.pop_back_val();
      for (BasicBlock *Succ : successors(Cur)) {
        if (Succ == Start)
          return true;
        if (Visited.insert(Succ).second)
          Worklist.push_back(Succ);
      }
    }
    return false;
  };

  while (SaveBB != EntryBB && CanReachSelf(SaveBB)) {
    DomTreeNode *Node = DT->getNode(SaveBB);
    if (!Node || !Node->getIDom())
      return false;
    SaveBB = Node->getIDom()->getBlock();
  }
  if (!SaveBB || SaveBB == EntryBB || !DT->isReachableFromEntry(SaveBB))
    return false;

  auto ComputeReachable = [](BasicBlock *Start, BasicBlock *StopAt) {
    SmallPtrSet<const BasicBlock *, 32> Visited;
    SmallVector<BasicBlock *, 32> Worklist;
    if (Start != StopAt && Visited.insert(Start).second)
      Worklist.push_back(Start);
    while (!Worklist.empty()) {
      BasicBlock *Cur = Worklist.pop_back_val();
      for (BasicBlock *Succ : successors(Cur))
        if (Succ != StopAt && Visited.insert(Succ).second)
          Worklist.push_back(Succ);
    }
    return Visited;
  };

  SmallPtrSet<const BasicBlock *, 32> ReachableFromSave =
      ComputeReachable(SaveBB, /*StopAt=*/nullptr);
  SmallPtrSet<const BasicBlock *, 32> ReachableWithoutSave =
      ComputeReachable(EntryBB, /*StopAt=*/SaveBB);

  constexpr unsigned MaxSharedRetSplits = 4;
  bool HasFastExit = false;
  SmallVector<BasicBlock *, 4> PureProtectedExits;
  struct SharedExitInfo {
    BasicBlock *ExitBB;
    SmallVector<BasicBlock *, 4> DirtyPreds;
  };
  SmallVector<SharedExitInfo, 4> SharedExitsToSplit;

  for (BasicBlock &BB : F) {
    if (!DT->isReachableFromEntry(&BB))
      continue;
    if (!findCheckLoc(BB, Opts))
      continue;

    bool FromSave = ReachableFromSave.contains(&BB);
    bool WithoutSave = ReachableWithoutSave.contains(&BB);
    if (WithoutSave && !FromSave) {
      HasFastExit = true;
    } else if (FromSave && !WithoutSave) {
      if (!DT->dominates(SaveBB, &BB))
        return false;
      PureProtectedExits.push_back(&BB);
    } else if (FromSave && WithoutSave) {
      if (F.hasOptSize() || !isa<ReturnInst>(BB.getTerminator()) ||
          BB.hasAddressTaken() ||
          SharedExitsToSplit.size() >= MaxSharedRetSplits)
        return false;

      unsigned NumInsts = 0;
      for (const Instruction &I : BB) {
        if (isa<PHINode>(I) || isa<DbgInfoIntrinsic>(I))
          continue;
        if (const auto *II = dyn_cast<IntrinsicInst>(&I))
          if (II->isLifetimeStartOrEnd() || isa<PseudoProbeInst>(II))
            continue;
        if (isa<CallBase>(I))
          return false;
        if (++NumInsts > Opts.stack_protector_max_ret_split_insts)
          return false;
      }

      SmallPtrSet<BasicBlock *, 8> DirtyPredSet;
      SmallVector<BasicBlock *, 4> DirtyPreds;
      bool HasCleanPred = false;
      for (BasicBlock *Pred : predecessors(&BB)) {
        if (!DT->isReachableFromEntry(Pred))
          continue;
        bool PredFromSave = ReachableFromSave.contains(Pred);
        bool PredWithoutSave = ReachableWithoutSave.contains(Pred);
        if (PredFromSave && PredWithoutSave)
          return false;
        if (PredFromSave) {
          if (DirtyPredSet.insert(Pred).second)
            DirtyPreds.push_back(Pred);
        } else {
          HasCleanPred = true;
        }
      }
      if (DirtyPreds.empty() || !HasCleanPred)
        return false;

      SharedExitsToSplit.push_back({&BB, std::move(DirtyPreds)});
      HasFastExit = true;
    }
  }

  if (!HasFastExit ||
      (PureProtectedExits.empty() && SharedExitsToSplit.empty()))
    return false;

  SmallVector<DominatorTree::UpdateType, 8> DTUpdates;
  const RemapFlags RF = RF_NoModuleLevelChanges | RF_IgnoreMissingLocals;
  for (SharedExitInfo &Info : SharedExitsToSplit) {
    BasicBlock *ExitBB = Info.ExitBB;
    SmallPtrSet<BasicBlock *, 8> DirtyPredSet(Info.DirtyPreds.begin(),
                                              Info.DirtyPreds.end());

    ValueToValueMapTy VMap;
    BasicBlock *SspBB = CloneBasicBlock(ExitBB, VMap, ".ssp", &F);
    SspBB->moveAfter(ExitBB);
    for (Instruction &I : *SspBB) {
      RemapInstruction(&I, VMap, RF);
      RemapDbgRecordRange(F.getParent(), I.getDbgRecordRange(), VMap, RF);
    }

    for (PHINode &PN : SspBB->phis())
      for (int I = PN.getNumIncomingValues() - 1; I >= 0; --I)
        if (!DirtyPredSet.contains(PN.getIncomingBlock(I)))
          PN.removeIncomingValue(I, /*DeletePHIIfEmpty=*/false);

    for (PHINode &PN : ExitBB->phis())
      for (int I = PN.getNumIncomingValues() - 1; I >= 0; --I)
        if (DirtyPredSet.contains(PN.getIncomingBlock(I)))
          PN.removeIncomingValue(I, /*DeletePHIIfEmpty=*/false);

    for (BasicBlock *Pred : Info.DirtyPreds) {
      Pred->getTerminator()->replaceSuccessorWith(ExitBB, SspBB);
      DTUpdates.push_back({DominatorTree::Delete, Pred, ExitBB});
      DTUpdates.push_back({DominatorTree::Insert, Pred, SspBB});
    }

    CheckedBBs.insert(SspBB);
    ++NumRetSplit;
  }

  if (DTU && !DTUpdates.empty())
    DTU->applyUpdates(DTUpdates);

  for (BasicBlock *ExitBB : PureProtectedExits)
    CheckedBBs.insert(ExitBB);

  ++NumFunSunk;
  return true;
}

bool InsertStackProtectors(
    const TargetLowering &TLI, const LibcallLoweringInfo &Libcalls, Function *F,
    DomTreeUpdater *DTU,
    const DenseMap<const AllocaInst *, MachineFrameInfo::SSPLayoutKind> &Layout,
    bool &HasPrologue, bool &HasIRCheck, bool &SunkPrologue,
    SmallPtrSetImpl<const BasicBlock *> &CheckedBBs) {
  const CodeGenOptions &Opts = getCodeGenOptions(*F);
  auto *M = F->getParent();

  // If the target wants to XOR the frame pointer into the guard value, it's
  // impossible to emit the check in IR, so the target *must* support stack
  // protection in SDAG.
  bool SupportsSelectionDAGSP =
      TLI.useStackGuardMixFP() ||
      (Opts.stack_protector_selectiondag &&
       !TLI.getTargetMachine().Options.EnableFastISel);
  AllocaInst *AI = nullptr; // Place on stack that stores the stack guard.
  BasicBlock *FailBB = nullptr;

  BasicBlock *GuardInsertBB = &F->getEntryBlock();
  if (trySinkStackProtector(*F, TLI, Layout, Opts, DTU, GuardInsertBB,
                            CheckedBBs))
    SunkPrologue = true;
  else
    GuardInsertBB = &F->getEntryBlock();

  for (BasicBlock &BB : llvm::make_early_inc_range(*F)) {
    // This is stack protector auto generated check BB, skip it.
    if (&BB == FailBB)
      continue;
    if (SunkPrologue && !CheckedBBs.contains(&BB))
      continue;
    Instruction *CheckLoc = findCheckLoc(BB, Opts);
    if (!CheckLoc)
      continue;

    // Generate prologue instrumentation if not already generated.
    if (!HasPrologue) {
      HasPrologue = true;
      SupportsSelectionDAGSP &=
          CreatePrologue(F, M, CheckLoc, &TLI, Libcalls, AI, GuardInsertBB);
    }

    // SelectionDAG based code generation. Nothing else needs to be done here.
    // The epilogue instrumentation is postponed to SelectionDAG.
    if (SupportsSelectionDAGSP)
      break;

    // Find the stack guard slot if the prologue was not created by this pass
    // itself via a previous call to CreatePrologue().
    if (!AI) {
      const CallInst *SPCall = findStackProtectorIntrinsic(*F);
      assert(SPCall && "Call to llvm.stackprotector is missing");
      AI = cast<AllocaInst>(SPCall->getArgOperand(1));
    }

    // Set HasIRCheck to true, so that SelectionDAG will not generate its own
    // version. SelectionDAG called 'shouldEmitSDCheck' to check whether
    // instrumentation has already been generated.
    HasIRCheck = true;

    // If we're instrumenting a block with a tail call, the check has to be
    // inserted before the call rather than between it and the return.
    Instruction *Prev = CheckLoc->getPrevNode();
    if (auto *CI = dyn_cast_if_present<CallInst>(Prev))
      if (CI->isTailCall() && isInTailCallPosition(*CI, TLI.getTargetMachine()))
        CheckLoc = Prev;

    // Generate epilogue instrumentation. The epilogue intrumentation can be
    // function-based or inlined depending on which mechanism the target is
    // providing.
    if (Function *GuardCheck = TLI.getSSPStackGuardCheck(*M, Libcalls)) {
      // Generate the function-based epilogue instrumentation.
      // The target provides a guard check function, generate a call to it.
      IRBuilder<> B(CheckLoc);
      LoadInst *Guard = B.CreateLoad(B.getPtrTy(), AI, true, "Guard");
      CallInst *Call = B.CreateCall(GuardCheck, {Guard});
      Call->setAttributes(GuardCheck->getAttributes());
      Call->setCallingConv(GuardCheck->getCallingConv());
    } else {
      // Generate the epilogue with inline instrumentation.
      // If we do not support SelectionDAG based calls, generate IR level
      // calls.
      //
      // For each block with a return instruction, convert this:
      //
      //   return:
      //     ...
      //     ret ...
      //
      // into this:
      //
      //   return:
      //     ...
      //     %1 = <stack guard>
      //     %2 = load StackGuardSlot
      //     %3 = icmp ne i1 %1, %2
      //     br i1 %3, label %CallStackCheckFailBlk, label %SP_return
      //
      //   SP_return:
      //     ret ...
      //
      //   CallStackCheckFailBlk:
      //     call void @__stack_chk_fail()
      //     unreachable

      // Create the FailBB. We duplicate the BB every time since the MI tail
      // merge pass will merge together all of the various BB into one including
      // fail BB generated by the stack protector pseudo instruction.
      if (!FailBB)
        FailBB = CreateFailBB(F, Libcalls);

      IRBuilder<> B(CheckLoc);
      Value *Guard = getStackGuard(TLI, Libcalls, M, B);
      LoadInst *LI2 = B.CreateLoad(B.getPtrTy(), AI, true);
      auto *Cmp = cast<ICmpInst>(B.CreateICmpNE(Guard, LI2));
      auto SuccessProb =
          BranchProbabilityInfo::getBranchProbStackProtector(true);
      auto FailureProb =
          BranchProbabilityInfo::getBranchProbStackProtector(false);
      MDNode *Weights = MDBuilder(F->getContext())
                            .createBranchWeights(FailureProb.getNumerator(),
                                                 SuccessProb.getNumerator());

      SplitBlockAndInsertIfThen(Cmp, CheckLoc,
                                /*Unreachable=*/false, Weights, DTU,
                                /*LI=*/nullptr, /*ThenBlock=*/FailBB);

      auto *BI = cast<CondBrInst>(Cmp->getParent()->getTerminator());
      BasicBlock *NewBB = BI->getSuccessor(1);
      NewBB->setName("SP_return");
      NewBB->moveAfter(&BB);

      Cmp->setPredicate(Cmp->getInversePredicate());
      BI->swapSuccessors();
    }
  }

  // Return if we didn't modify any basic blocks. i.e., there are no return
  // statements in the function.
  return HasPrologue;
}

BasicBlock *CreateFailBB(Function *F, const LibcallLoweringInfo &Libcalls) {
  auto *M = F->getParent();
  LLVMContext &Context = F->getContext();
  BasicBlock *FailBB = BasicBlock::Create(Context, "CallStackCheckFailBlk", F);
  IRBuilder<> B(FailBB);
  if (F->getSubprogram())
    B.SetCurrentDebugLocation(
        DILocation::get(Context, 0, 0, F->getSubprogram()));
  bool IsSmashHandler = false;
  RTLIB::LibcallImpl ChkFailImpl =
      Libcalls.getLibcallImpl(RTLIB::STACKPROTECTOR_CHECK_FAIL);
  if (ChkFailImpl == RTLIB::Unsupported) {
    ChkFailImpl = Libcalls.getLibcallImpl(RTLIB::STACK_SMASH_HANDLER);
    IsSmashHandler = true;
  }

  if (ChkFailImpl == RTLIB::Unsupported) {
    Context.emitError("no libcall available for stack protector");
    B.CreateUnreachable();
    return FailBB;
  }

  FunctionCallee StackChkFail =
      Libcalls.getRuntimeLibcallsInfo().getOrInsertLibcallDecl(*M, ChkFailImpl);

  CallInst *Call;
  if (IsSmashHandler) {
    Call =
        B.CreateCall(StackChkFail, B.CreateGlobalString(F->getName(), "SSH"));
  } else {
    Call = B.CreateCall(StackChkFail);
  }

  Call->setCallingConv(Libcalls.getLibcallImplCallingConv(ChkFailImpl));
  Call->addFnAttr(Attribute::NoReturn);
  B.CreateUnreachable();
  return FailBB;
}
