// Copyright 2019- RSD contributors.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.


// 
// --- Fetch unit types
//

package FetchUnitTypes;

import MicroArchConf::*;
import BasicTypes::*;
import MemoryMapTypes::*;

//
// BTB
//

localparam FETCH_GROUP_BYTE_NUM = FETCH_WIDTH * INSN_BYTE_WIDTH;
localparam BTB_ENTRY_NUM = CONF_BTB_ENTRY_NUM;

// The two-way replacement policy allocates the way opposite the last write to the set.
localparam BTB_WAY_NUM = 2;
localparam BTB_SET_NUM = BTB_ENTRY_NUM / BTB_WAY_NUM;
// Four-wide fetch has room for a wider tag in the same byte-aligned RAM way.
// With 512 sets, use {PC[15:12], PC[9:4]} to distinguish nearby successor groups.
localparam BTB_TAG_HIGH_WIDTH = FETCH_WIDTH == 4 ? 4 : 3;
localparam BTB_TAG_LOW_WIDTH = FETCH_WIDTH == 4 ? 6 : 4;
localparam BTB_TAG_HIGH_LSB = FETCH_WIDTH == 4 && BTB_SET_NUM > 1 ?
                              $clog2(BTB_SET_NUM) - 1 : $clog2(BTB_SET_NUM);
localparam BTB_TAG_WIDTH = BTB_TAG_HIGH_WIDTH + BTB_TAG_LOW_WIDTH;
localparam BTB_CONTENTS_ADDR_WIDTH = 13;

typedef logic [(BTB_SET_NUM > 1 ? $clog2(BTB_SET_NUM) : 1)-1:0] BTB_SetIndexPath;
typedef logic [$clog2(BTB_WAY_NUM)-1:0] BTB_WayIndexPath;
typedef logic [(FETCH_WIDTH > 1 ? $clog2(FETCH_WIDTH) : 1)-1:0] BTB_OffsetPath;
typedef logic [BTB_CONTENTS_ADDR_WIDTH-1:0] BTB_AddrPath;

typedef struct packed {
    logic [BTB_TAG_WIDTH-1:0] block; // Partial tag of the aligned fetch group.
    BTB_OffsetPath offset;            // Instruction position within that group.
} BTB_Tag;

localparam BTB_QUEUE_SIZE = 4;

typedef struct packed {
    BTB_Tag tag;
    BTB_AddrPath data;
    BTB_BranchType brType;
} BTB_Entry;

// The predecessor supplies the set. The current fetch group supplies the tag and offset.
function automatic PC_Path ToFetchGroupNumber(PC_Path addr);
    return addr / FETCH_GROUP_BYTE_NUM;
endfunction

// Byte address of the first instruction in the fetch group.
function automatic PC_Path ToFetchGroupBase(PC_Path addr);
    return addr & ~PC_Path'(FETCH_GROUP_BYTE_NUM - 1);
endfunction

function automatic BTB_OffsetPath ToFetchGroupOffset(PC_Path addr);
    return BTB_OffsetPath'((addr >> INSN_ADDR_BIT_WIDTH) % FETCH_WIDTH);
endfunction

function automatic BTB_SetIndexPath ToBTB_Set(PC_Path addr);
    return BTB_SetIndexPath'(ToFetchGroupNumber(addr) % BTB_SET_NUM);
endfunction

function automatic BTB_Tag ToBTB_Tag(PC_Path addr);
    BTB_Tag tag;
    PC_Path groupNumber;
    groupNumber = ToFetchGroupNumber(addr);
    // The predecessor supplies the set. Keep both nearby and distant successors distinguishable.
    tag.block = {groupNumber[BTB_TAG_HIGH_LSB +: BTB_TAG_HIGH_WIDTH], groupNumber[BTB_TAG_LOW_WIDTH-1:0]};
    tag.offset = ToFetchGroupOffset(addr);
    return tag;
endfunction

function automatic BTB_AddrPath ToBTB_Addr(PC_Path addr);
    return addr[
        INSN_ADDR_BIT_WIDTH + BTB_CONTENTS_ADDR_WIDTH - 1:
        INSN_ADDR_BIT_WIDTH
    ];
endfunction

function automatic PC_Path ToRawAddrFromBTB_Addr(BTB_AddrPath addr, PC_Path pc);
    return 
    {
        pc[PC_WIDTH-1 : BTB_CONTENTS_ADDR_WIDTH + 2],
        addr[BTB_CONTENTS_ADDR_WIDTH-1 : 0],
        2'b0
    };
endfunction


//
// GShare
//

// Select Gshare (TRUE) or Bimodal (FALSE) for direction prediction.
localparam bit USE_GSHARE = TRUE;
localparam BRANCH_GLOBAL_HISTORY_BIT_WIDTH = CONF_BRANCH_GLOBAL_HISTORY_BIT_WIDTH;
localparam TAKEN_HISTORY_PC_WIDTH = 5;
typedef logic [BRANCH_GLOBAL_HISTORY_BIT_WIDTH-1 : 0] BranchGlobalHistoryPath;

// Mix the low five word-address bits of each taken branch into the path history.
function automatic BranchGlobalHistoryPath AdvanceTakenHistory(BranchGlobalHistoryPath history, PC_Path branchPC);
    return (history << 1) ^ BranchGlobalHistoryPath'(branchPC[INSN_ADDR_BIT_WIDTH +: TAKEN_HISTORY_PC_WIDTH]);
endfunction


//
// PHT
//

localparam PHT_ENTRY_NUM = CONF_PHT_ENTRY_NUM;
localparam PHT_ENTRY_NUM_BIT_WIDTH = $clog2(PHT_ENTRY_NUM);
typedef logic [PHT_ENTRY_NUM_BIT_WIDTH-1:0] PHT_IndexPath;

typedef struct packed {
    logic pred;       // Predicted direction: 1 for taken.
    logic hysteresis; // A strong prediction (1) survives one contrary outcome.
} PHT_EntryPath;

localparam PHT_EntryPath PHT_WEAK_TAKEN = '{pred: TRUE, hysteresis: FALSE};
localparam PHT_EntryPath PHT_STRONG_NOT_TAKEN = '{pred: FALSE, hysteresis: TRUE};

function automatic PHT_EntryPath UpdatePHT_Entry(PHT_EntryPath entry, logic taken);
    return '{pred: entry.hysteresis ? entry.pred : taken, hysteresis: entry.pred == taken};
endfunction


localparam PHT_QUEUE_SIZE = 4;


localparam PHT_ROW_NUM = PHT_ENTRY_NUM / FETCH_WIDTH;
typedef logic [$clog2(PHT_ROW_NUM > 1 ? PHT_ROW_NUM : 2)-1:0] PHT_RowIndexPath;

// Read the successor's counter group using the predecessor's PC and entry history.
function automatic PHT_RowIndexPath ToPHT_Row(PC_Path pc, BranchGlobalHistoryPath history);
    PHT_IndexPath index;
    index = PHT_IndexPath'(pc >> INSN_ADDR_BIT_WIDTH);
    index[PHT_ENTRY_NUM_BIT_WIDTH-1 -: BRANCH_GLOBAL_HISTORY_BIT_WIDTH] ^= history;
    return PHT_RowIndexPath'(index / FETCH_WIDTH);
endfunction

// Both table addresses and the successor's entry history come from the same predecessor.
localparam BTB_SOURCE_WIDTH = $clog2(BTB_SET_NUM) + $clog2(FETCH_WIDTH);
localparam TABLE_SOURCE_WIDTH = BTB_SOURCE_WIDTH > PHT_ENTRY_NUM_BIT_WIDTH ?
                                BTB_SOURCE_WIDTH : PHT_ENTRY_NUM_BIT_WIDTH;
// Division or modulo by non-powers of two can also depend on high PC bits.
localparam BRANCH_SOURCE_WIDTH = ((FETCH_WIDTH & (FETCH_WIDTH - 1)) != 0 ||
                                  (BTB_SET_NUM & (BTB_SET_NUM - 1)) != 0) ?
                                 PC_WIDTH - INSN_ADDR_BIT_WIDTH :
                                 (TABLE_SOURCE_WIDTH > TAKEN_HISTORY_PC_WIDTH ?
                                  TABLE_SOURCE_WIDTH : TAKEN_HISTORY_PC_WIDTH);
typedef logic [BRANCH_SOURCE_WIDTH-1:0] BranchSourcePath;

typedef struct packed {
    BranchSourcePath source; // Low word-PC bits of the taken branch or the predecessor fetch PC.
    BranchGlobalHistoryPath history; // History on entry to the predecessor.
    logic taken;
} BranchHistoryContextPath;

function automatic BranchHistoryContextPath MakeBranchHistoryContext(
    PC_Path pc, BranchGlobalHistoryPath history, logic taken
);
    return '{source: BranchSourcePath'(pc >> INSN_ADDR_BIT_WIDTH), history: history, taken: taken};
endfunction

// Reconstruct the byte-address bits used by ToBTB_Set, ToPHT_Row and AdvanceTakenHistory.
function automatic PC_Path BranchContextPC(BranchHistoryContextPath ctx);
    return PC_Path'(ctx.source) << INSN_ADDR_BIT_WIDTH;
endfunction

function automatic BranchGlobalHistoryPath BranchContextHistory(BranchHistoryContextPath ctx);
    return ctx.taken ? AdvanceTakenHistory(ctx.history, BranchContextPC(ctx)) : ctx.history;
endfunction

function automatic BTB_SetIndexPath BranchContextBTB_Set(BranchHistoryContextPath ctx);
    return ToBTB_Set(BranchContextPC(ctx));
endfunction

function automatic PHT_RowIndexPath BranchContextPHT_Row(BranchHistoryContextPath ctx);
    return ToPHT_Row(BranchContextPC(ctx), ctx.history);
endfunction

function automatic PHT_IndexPath ToPHT_TrainingIndex(BranchHistoryContextPath ctx, PC_Path branchPC);
    return PHT_IndexPath'(BranchContextPHT_Row(ctx) * FETCH_WIDTH + ToFetchGroupOffset(branchPC));
endfunction

typedef struct packed {
    logic valid;
    BranchHistoryContextPath ctx;
} BranchLookupPath;

localparam RAS_ENTRY_NUM = 4;
typedef logic [$clog2(RAS_ENTRY_NUM)-1:0] RAS_IndexPath;

// All instructions in a fetch group share the table lookup and the RAS top before prediction.
typedef struct packed {
    BranchLookupPath brLookup;
    RAS_IndexPath rasPtr;
} BranchGroupPredPath;

// Prediction and training information retained for each instruction offset.
typedef struct packed {
    logic btbHit;
    BTB_WayIndexPath btbHitWay;
    logic predTaken;
    PHT_EntryPath phtPrevValue;
} BranchInsnPredPath;

typedef struct packed {
    PC_Path takenAddr; // Selected target when predTaken is set.
    BTB_BranchType btbBrType;
    BranchInsnPredPath insn;
    BranchGroupPredPath group;
} BranchPred;

typedef struct packed {
    PC_Path takenAddr;
    logic btbNeedsUpdate; // Decode saw a BTB miss or type mismatch, or supplied a corrected target.
    BranchInsnPredPath insn;
    BranchGroupPredPath group;
} DecodedBranchPredPath;

// One queue entry describes all instructions accepted together by Rename.
localparam FETCH_GROUP_QUEUE_SIZE = 32; // The PC table has two banks of 16 entries.
typedef logic [$clog2(FETCH_GROUP_QUEUE_SIZE)-1:0] FetchGroupIndexPath;
typedef struct packed {
    FetchGroupIndexPath index;
    BTB_OffsetPath offset;
} FetchGroupRefPath;

typedef struct packed {
    logic btbNeedsUpdate; // Belongs to the same instruction as takenAddr.
    BranchGroupPredPath groupPred;
    BranchInsnPredPath [FETCH_WIDTH-1:0] insnPred;
} FetchGroupMetadataPath;

typedef struct packed {
    PC_Path firstPC; // The first instruction accepted by Rename can be mid-group.
    PC_Path takenAddr; // Only the predicted-taken instruction in this group uses the target.
    FetchGroupMetadataPath metadata;
} FetchGroupEntryPath;

function automatic PC_Path FetchGroupPC(FetchGroupEntryPath entry, BTB_OffsetPath offset);
    return ToFetchGroupBase(entry.firstPC) | (PC_Path'(offset) << INSN_ADDR_BIT_WIDTH);
endfunction

// The checkpoint precedes the redirecting instruction.
function automatic RAS_IndexPath RecoverRAS_Ptr(RAS_IndexPath ptr, BTB_BranchType brType, logic taken);
    if (taken && brType == BTB_CALL)
        return ptr + RAS_IndexPath'(1);
    if (taken && brType inside {BTB_RETURN, BTB_RETURN_OFFSET})
        return ptr - RAS_IndexPath'(1);
    return ptr;
endfunction

// The successor restarts from the predecessor that supplied its prediction rows.
typedef struct packed {
    BranchHistoryContextPath ctx;
    RAS_IndexPath rasPtr;
} BranchRecoveryPath;

function automatic BranchHistoryContextPath RecoverBranchHistory(
    PC_Path pc, BranchLookupPath lookup, logic resumeTaken
);
    // A is the predecessor that supplied the BTB/PHT rows for B, the fetch group containing pc.
    // On taken -> untaken or a serialized fall-through, reuse A's context if pc+4 is still in B.
    // If pc+4 crosses the group boundary, B supplies the rows for the next group.
    // On untaken -> taken or taken -> taken with a wrong target, B supplies the rows
    // even when the corrected target is inside B.
    if (lookup.valid && !resumeTaken &&
        ToFetchGroupOffset(pc) != BTB_OffsetPath'(FETCH_WIDTH - 1))
        return lookup.ctx;
    return MakeBranchHistoryContext(pc, USE_GSHARE ? BranchContextHistory(lookup.ctx) : '0, resumeTaken);
endfunction

typedef struct packed {
    logic valid;
    PC_Path pc;
    logic rasPush; // Decode fills a return address missed at Fetch.
    PC_Path rasReturnPC;
    logic restorePredCtx;
    BranchRecoveryPath predCtx;
} FetchRedirectPath;

//
// Result/prediction
//

typedef struct packed // struct BranchResult
{
    PC_Path brAddr;     // The address of a executed branch.
    PC_Path nextAddr;   // The next address of a executed branch.
    logic execTaken;    // The execution result of a branch's direction.
    logic predTaken;    // The prediction result of a branch's direction.
    BTB_BranchType brType;
    logic mispred;      // Whether the prediction result of this branch is incorrect.
    logic btbHit;       // Tag hit at Fetch, even if Decode changed the target.
    BTB_WayIndexPath btbHitWay;
    logic btbEntryCorrect;  // The hit entry needs no type or target update.
    logic valid;        // Whether this result is valid or not.

    PHT_EntryPath phtPrevValue;             // PHT state at prediction time
    BranchGroupPredPath groupPred;
} BranchResult;

endpackage : FetchUnitTypes
