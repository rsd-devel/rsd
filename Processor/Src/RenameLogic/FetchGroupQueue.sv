// Copyright 2026 RSD contributors.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.

`include "BasicMacros.sv"

import BasicTypes::*;
import MemoryMapTypes::*;
import FetchUnitTypes::*;

// One accepted Rename bundle shares one row. Only its instruction offsets differ.
module FetchGroupQueue(
    FetchGroupQueueIF.FetchGroupQueue port,
    ActiveListIF.FetchGroupQueue activeList
);
    `RSD_STATIC_ASSERT(FETCH_GROUP_QUEUE_SIZE >= 4 && FETCH_GROUP_QUEUE_SIZE % 2 == 0,
        "Adjacent PC reads require two equal banks of at least two rows.");

    function automatic FetchGroupIndexPath NextIndex(FetchGroupIndexPath index);
        // Power-of-two depths wrap by truncation; other even depths wrap at the last row.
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

    // Until K+1 arrives, the latest row's successor is the target accepted by Rename.
    PC_Path newestTarget;
    FetchGroupIndexPath newestIndex;
    always_ff @(posedge port.clk) begin
        if (port.allocate) begin
            newestIndex <= tail;
            newestTarget <= port.writeData.takenAddr;
        end
    end

    typedef struct packed {
        PC_Path firstPC;
        FetchGroupMetadataPath metadata;
    } BankRowPath;

    localparam COMMIT_PORT = INT_ISSUE_WIDTH;
    localparam READ_NUM = INT_ISSUE_WIDTH + 1;
    typedef logic [$clog2(FETCH_GROUP_QUEUE_SIZE / 2)-1:0] BankIndexPath;
    BankRowPath bankRow[2][READ_NUM];

    // Rename writes one bank. Each integer port reads K and K+1; Commit needs only K.
    for (genvar b = 0; b < 2; b++) begin : bank
        logic writeEnable[1];
        BankIndexPath writeIndex[1];
        BankRowPath writeData[1], readData[READ_NUM];
        BankIndexPath readIndex[READ_NUM];
        always_comb begin
            writeEnable[0] = port.allocate && tail[0] == b;
            writeIndex[0] = BankIndexPath'(tail >> 1);
            writeData[0].firstPC = port.writeData.firstPC;
            writeData[0].metadata = port.writeData.metadata;
            bankRow[b] = readData;
            for (int i = 0; i < INT_ISSUE_WIDTH; i++) begin
                readIndex[i] = BankIndexPath'((port.intReadIndex[i][0] == b ?
                    port.intReadIndex[i] : NextIndex(port.intReadIndex[i])) >> 1);
            end
            readIndex[COMMIT_PORT] = BankIndexPath'(port.commitReadIndex >> 1);
        end
        DistributedMultiPortRAM #(
            .ENTRY_NUM(FETCH_GROUP_QUEUE_SIZE / 2), .ENTRY_BIT_SIZE($bits(BankRowPath)),
            .READ_NUM(READ_NUM), .WRITE_NUM(1)
        ) ram(
            .clk(port.clk), .we(writeEnable), .wa(writeIndex), .wv(writeData), .ra(readIndex), .rv(readData)
        );
    end

    for (genvar i = 0; i < INT_ISSUE_WIDTH; i++) begin : intLane
        FetchGroupIndexPath index;
        FetchGroupEntryPath row, regRow;
        always_ff @(posedge port.clk) regRow <= row;
        always_comb begin
            index = port.intReadIndex[i];
            row.firstPC = bankRow[index[0]][i].firstPC;
            row.metadata = bankRow[index[0]][i].metadata;
            row.takenAddr = index == newestIndex ? newestTarget : bankRow[!index[0]][i].firstPC;
            port.intReadData[i] = regRow;
        end
    end

    PC_Path regCommitPC;
    always_ff @(posedge port.clk) regCommitPC <= bankRow[port.commitReadIndex[0]][COMMIT_PORT].firstPC;
    always_comb begin
        port.commitReadData = '0;
        port.commitReadData.firstPC = regCommitPC;
    end
endmodule
