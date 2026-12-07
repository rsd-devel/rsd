// Copyright 2019- RSD contributors.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.


//
// Load queue
//

`include "BasicMacros.sv"

import BasicTypes::*;
import MemoryMapTypes::*;
import LoadStoreUnitTypes::*;

// Convert a pointer of an active list to an "age."
// An "age" is directly compared with a comparator.
function automatic LoadQueueCountPath LoadQueuePtrToAge(LoadQueueIndexPath ptr, LoadQueueIndexPath head);
    LoadQueueCountPath age;
    age = ptr;
    if (ptr < head)
        return age + LOAD_QUEUE_ENTRY_NUM; // Wrap around.
    else
        return age;
endfunction

module LoadQueue(
    LoadStoreUnitIF.LoadQueue port,
    RecoveryManagerIF.LoadQueue recovery
);

    logic reset;

    // Head and tail pointers.
    // This head pointer refers the next entry of the last valid entry.
    LoadQueueIndexPath headPtr;
    LoadQueueIndexPath tailPtr;

    // FIFO controller.
    logic push; // push request.
    RenameLaneCountPath pushCount;  // pushed count.
    LoadQueueCountPath curCount;    // current size.
    SetTailMultiWidthQueuePointer #(LOAD_QUEUE_ENTRY_NUM, 0, 0, 0, RENAME_WIDTH, COMMIT_WIDTH)
        loadQueuePointer(
            .clk(port.clk),
            .rst(reset),
            .pop(port.releaseLoadQueue),
            .popCount(port.releaseLoadQueueEntryNum),
            .push(push),
            .pushCount(pushCount),
            .setTail(recovery.toRecoveryPhase),
            .setTailPtr(recovery.loadQueueRecoveryTailPtr),
            .count(curCount),
            .headPtr(headPtr),
            .tailPtr(tailPtr)
        );

    always_comb begin
        // Generate push signals.
        pushCount = 0;
        for ( int i = 0; i < RENAME_WIDTH; i++ ) begin
            if (tailPtr + pushCount < LOAD_QUEUE_ENTRY_NUM) begin
                port.allocatedLoadQueuePtr[i] = tailPtr + pushCount;
            end
            else begin
                // Out of range of load queue
                port.allocatedLoadQueuePtr[i] = 
                    tailPtr + pushCount - LOAD_QUEUE_ENTRY_NUM;
            end
            pushCount += port.allocateLoadQueue[i];
        end
        push = pushCount > 0;

        // Keep one slot empty so the tail cannot catch the head on allocation.
        port.loadQueueAllocatable =
            curCount + port.loadQueueRequestCount < LOAD_QUEUE_ENTRY_NUM;

        recovery.loadQueueHeadPtr = headPtr;
    end


    // Address and finish flag storage.
    LoadQueueEntry      loadQueue[LOAD_QUEUE_ENTRY_NUM];
    LoadQueueIndexPath  executedLoadQueuePtrByLoad[LOAD_ISSUE_WIDTH];
    LSQ_BlockAddrPath   executedLoadAddr[LOAD_ISSUE_WIDTH];
    LSQ_BlockWordEnablePath executedLoadWordRE[LOAD_ISSUE_WIDTH];
    logic executedLoadRegValid[LOAD_ISSUE_WIDTH];
    always_ff @(posedge port.clk) begin
        if (reset) begin
            for (int i = 0; i < LOAD_QUEUE_ENTRY_NUM; i++) begin
                loadQueue[i].finished <= FALSE;
            end
        end
        else begin
            for (int i = 0; i < LOAD_ISSUE_WIDTH; i++) begin
                if (port.executeLoad[i]) begin
                    loadQueue[ executedLoadQueuePtrByLoad[i] ].regValid <= executedLoadRegValid[i];
                    loadQueue[ executedLoadQueuePtrByLoad[i] ].finished <= TRUE;
                    loadQueue[ executedLoadQueuePtrByLoad[i] ].address <= executedLoadAddr[i];
                    loadQueue[ executedLoadQueuePtrByLoad[i] ].wordRE <= executedLoadWordRE[i];
                    loadQueue[ executedLoadQueuePtrByLoad[i] ].mdtIndex <= port.executedLoadMDT_Index[i];
                end
            end

            for (int i = 0; i < RENAME_WIDTH; i++) begin
                if (port.allocateLoadQueue[i]) begin
                    loadQueue[ port.allocatedLoadQueuePtr[i] ].finished <= FALSE;
                end
            end
        end
    end

    always_comb begin
        for (int i = 0; i < LOAD_ISSUE_WIDTH; i++) begin
            executedLoadRegValid[i] = port.executedLoadRegValid[i];
            executedLoadQueuePtrByLoad[i] = port.executedLoadQueuePtrByLoad[i];
            executedLoadAddr[i] = LSQ_ToBlockAddr(port.executedLoadAddr[i]);
            executedLoadWordRE[i] =
                LSQ_ToBlockWordEnable(
                    port.executedLoadAddr[i],
                    port.executedLoadMemAccessMode[i]
                );
        end
    end



    // Store-load access order violation detector.

    // A picker of violated entries.
    LoadQueueIndexPath executedLoadQueuePtrByStore[STORE_ISSUE_WIDTH];
    LoadQueueOneHotPath addrMatch[STORE_ISSUE_WIDTH];    // The outputs of address comparators.
    LoadQueueIndexPath pickedPtr[STORE_ISSUE_WIDTH];
    logic picked[STORE_ISSUE_WIDTH];  // This flag is true if violation is detected.
    generate
        for(genvar i = 0; i < STORE_ISSUE_WIDTH; i++) begin
            CircularRangePicker #(
                .ENTRY_NUM(LOAD_QUEUE_ENTRY_NUM)
            ) picker(
                .headPtr(executedLoadQueuePtrByStore[i]),
                .tailPtr(tailPtr),
                .request(addrMatch[i]),
                .grantPtr(pickedPtr[i]),
                .picked(picked[i])
            );
        end
    endgenerate

    // This flags are TRUE if violation is detected.
    logic violation[STORE_ISSUE_WIDTH];

    // The addresses of executed stores/loads.
    LSQ_BlockAddrPath executedStoreAddr[STORE_ISSUE_WIDTH];
    LSQ_BlockWordEnablePath executedStoreWordWE[STORE_ISSUE_WIDTH];

    // Train the predictor entry of the load that conflicted with this store.
    MDT_IndexPath conflictLoadMDT_Index[STORE_ISSUE_WIDTH];
    
    always_comb begin

        // Generate a reset signal.
        reset = port.rst;


        // Detect access order violation between already executed loads and
        // a currently executed store.
        for (int si = 0; si < STORE_ISSUE_WIDTH; si++) begin
            violation[si] = FALSE;
            conflictLoadMDT_Index[si] = '0;
            executedStoreAddr[si] = LSQ_ToBlockAddr(port.loadQueueSearchAddr[si]);
            executedStoreWordWE[si] = LSQ_ToBlockWordEnable(
                port.loadQueueSearchAddr[si],
                port.loadQueueSearchMemAccessMode[si]
            );
            executedLoadQueuePtrByStore[si] = port.executedLoadQueuePtrByStore[si];
        end

        // Compares a stored address and already executed load addresses.
        for (int si = 0; si < STORE_ISSUE_WIDTH; si++) begin
            for (int lqe = 0; lqe < LOAD_QUEUE_ENTRY_NUM; lqe++) begin
                addrMatch[si][lqe] =
                    loadQueue[lqe].finished &&
                    loadQueue[lqe].regValid &&
                    loadQueue[lqe].address == executedStoreAddr[si] &&
                    (loadQueue[lqe].wordRE & executedStoreWordWE[si]) != '0;
            end
        end

        for (int si = 0; si < STORE_ISSUE_WIDTH; si++) begin
            if (!port.searchLoadQueue[si]) begin
                continue;
            end

            // A same-cycle violation below takes priority over a recorded load.
            violation[si] = picked[si];
            if (picked[si] && pickedPtr[si] < LOAD_QUEUE_ENTRY_NUM) begin
                conflictLoadMDT_Index[si] = loadQueue[pickedPtr[si]].mdtIndex;
            end

            for (int li = 0; li < LOAD_ISSUE_WIDTH; li++) begin

                // Continue if this slot is not a load.
                if (!port.executeLoad[li]) begin
                    continue;
                end

                // Check an address.
                // If the addresses of a load and a store are different, violation
                // does not occur.
                if (executedLoadAddr[li] != executedStoreAddr[si]) begin
                    // 現在は、LoadStoreのレーンがsplitであることが前提。
                    // unifiedに戻した場合は、同じレーンのアドレスを比較しないよう注意。
                    continue;
                end

                if ((executedLoadWordRE[li] & executedStoreWordWE[si]) == '0) begin
                    // 上の比較器ではベクタ単位でアドレスを比較するが、
                    // ワード単位でアクセス範囲が被って無ければ、
                    // バイオレーションとしない。
                    continue;
                end

                // Check orders.
                if (LoadQueuePtrToAge(port.executedLoadQueuePtrByLoad[li], headPtr) >=
                    LoadQueuePtrToAge(executedLoadQueuePtrByStore[si], headPtr)
                ) begin
                    // Violation is caused by load & store executed in this cycle.
                    violation[si] = TRUE;
                    conflictLoadMDT_Index[si] = port.executedLoadMDT_Index[li];
                end
            end
        end

        // Send write address of Memory dependent predictor with IF.
        port.conflictLoadMDT_Index = conflictLoadMDT_Index;
        
        // Output violation information.
        for (int i = 0; i < STORE_ISSUE_WIDTH; i++) begin
            port.conflict[i] = violation[i];
        end
        /*
        for (int i = STORE_ISSUE_LANE_BEGIN; i < MEM_ISSUE_WIDTH; i++) begin
            port.conflict[i] = violation[i - STORE_ISSUE_LANE_BEGIN];
        end
        */
    end

    generate
        // A single allocation returns the head exactly when the queue was empty.
        for (genvar i = 0; i < RENAME_WIDTH; i++) begin : CheckSingleAllocation
            `RSD_ASSERT_CLK(
                port.clk,
                port.rst || !port.allocateLoadQueue[i] || pushCount != 1 ||
                    ((curCount == 0) == (port.allocatedLoadQueuePtr[i] == headPtr)),
                "Single LQ allocation at the head must agree with the empty state."
            );
        end

        for (genvar i = 0; i < STORE_ISSUE_WIDTH; i++) begin : assertionBlock
            //  |----S---h***L**t----|
            `RSD_ASSERT_CLK(
                port.clk, 
                !(port.searchLoadQueue[i] && headPtr < tailPtr && executedLoadQueuePtrByStore[i] < headPtr),
                "1: A store's executedLoadQueuePtr is illegal."
            );

            //  |----h***L**t--S----|
            `RSD_ASSERT_CLK(
                port.clk, 
                 !(port.searchLoadQueue[i] && headPtr < tailPtr && tailPtr < executedLoadQueuePtrByStore[i]),
                "2: A store's executedLoadQueuePtr is illegal."
            );

            //  |******t--S--h***L***|
            `RSD_ASSERT_CLK(
                port.clk, 
                !(port.searchLoadQueue[i] && tailPtr <= headPtr &&
                tailPtr < executedLoadQueuePtrByStore[i] && executedLoadQueuePtrByStore[i] < headPtr),
                "3: A store's executedLoadQueuePtr is illegal."
            );
        end
    endgenerate

endmodule : LoadQueue

