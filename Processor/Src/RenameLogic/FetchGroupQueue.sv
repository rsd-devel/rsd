// Copyright 2026 RSD contributors.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.

`include "BasicMacros.sv"

import BasicTypes::*;
import FetchUnitTypes::*;

// One accepted Rename bundle shares one row. Only its instruction offsets differ.
module FetchGroupQueue(
    FetchGroupQueueIF.FetchGroupQueue port,
    ActiveListIF.FetchGroupQueue activeList
);
    `RSD_STATIC_ASSERT(FETCH_GROUP_QUEUE_SIZE > 1, "The fetch group queue requires at least two rows.");

    function automatic FetchGroupIndexPath NextIndex(FetchGroupIndexPath index);
        // Power-of-two depths wrap by truncation; other sizes follow the ActiveList configuration.
        if ((FETCH_GROUP_QUEUE_SIZE & (FETCH_GROUP_QUEUE_SIZE - 1)) != 0 &&
            index == FetchGroupIndexPath'(FETCH_GROUP_QUEUE_SIZE - 1))
            return '0;
        return index + 1'b1;
    endfunction

    FetchGroupIndexPath head, tail, nextHead, nextTail;
    always_ff @(posedge port.clk) begin
        if (port.rst) begin
            head <= '0;
            tail <= '0;
        end
        else begin
            head <= nextHead;
            tail <= nextTail;
        end
    end

    always_comb begin
        nextHead = head;
        // Keep the last retired row: a younger op in it may still be in flight.
        for (int i = 0; i < COMMIT_WIDTH; i++) begin
            if (i < activeList.popHeadNum)
                nextHead = activeList.readData[i].fetchGroup.index;
        end
        if (activeList.validEntryNum == 0)
            nextHead = tail;

        nextTail = tail;
        if (activeList.restoreFetchGroupTail && activeList.validEntryNum != 0)
            nextTail = NextIndex(activeList.readData[0].fetchGroup.index);
        else if (port.allocate)
            nextTail = NextIndex(tail);
    end

    always_comb begin
        // Each allocated row has an ActiveList entry, except the retained head.
        // An empty ActiveList allows immediate reuse of that last row as well.
        port.allocatable = !activeList.restoreFetchGroupTail &&
            (head != tail || activeList.validEntryNum == 0);
        port.allocatedIndex = tail;
    end

    FetchGroupEntryPath intReadData[INT_ISSUE_WIDTH], regIntReadData[INT_ISSUE_WIDTH];
    FetchGroupEntryPath commitReadData, regCommitReadData;

    // Capture each LUT RAM output at the issue/commit edge, before a concurrent write to the same row.
    always_ff @(posedge port.clk) begin
        regIntReadData <= intReadData;
        regCommitReadData <= commitReadData;
    end

    always_comb begin
        port.intReadData = regIntReadData;
        port.commitReadData = regCommitReadData;
    end

    // With registered outputs Vivado can infer block RAM unless the array is marked distributed.
    for (genvar i = 0; i < INT_ISSUE_WIDTH; i++) begin : intLane
        DistributedDualPortRAM #(
            .ENTRY_NUM(FETCH_GROUP_QUEUE_SIZE), .ENTRY_BIT_SIZE($bits(FetchGroupEntryPath)),
            .VIVADO_RAM_STYLE("distributed")
        ) ram(
            .clk(port.clk), .we(port.allocate), .wa(tail), .wv(port.writeData),
            .ra(port.intReadIndex[i]), .rv(intReadData[i])
        );
    end
    DistributedDualPortRAM #(
        .ENTRY_NUM(FETCH_GROUP_QUEUE_SIZE), .ENTRY_BIT_SIZE($bits(FetchGroupEntryPath)),
        .VIVADO_RAM_STYLE("distributed")
    ) commitRAM(
        .clk(port.clk), .we(port.allocate), .wa(tail), .wv(port.writeData),
        .ra(port.commitReadIndex), .rv(commitReadData)
    );
endmodule
