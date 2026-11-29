// Copyright 2019- RSD contributors.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.

import BasicTypes::*;
import SchedulerTypes::*;

// At dispatch, each matching destination contributes its own IQ bit to the new row.
module ProducerCAM (
    input logic clk, rst,
    input logic dispatch[DISPATCH_WIDTH],
    input IssueQueueIndexPath dispatchPtr[DISPATCH_WIDTH],
    input SchedulerSrcTag srcTag[DISPATCH_WIDTH],
    input SchedulerRegTag dstTag[DISPATCH_WIDTH],
    input logic wakeup[WAKEUP_WIDTH],
    input IssueQueueIndexPath wakeupPtr[WAKEUP_WIDTH],
    input IssueQueueOneHotPath flushed,
    output IssueQueueOneHotPath dependencies[DISPATCH_WIDTH]
);
    PRegNumPath destination[ISSUE_QUEUE_ENTRY_NUM], nextDestination[ISSUE_QUEUE_ENTRY_NUM];
    IssueQueueOneHotPath pending, nextPending, searchable;

    function automatic logic MatchesSource(input SchedulerSrcTag sources, input PRegNumPath dest);
        logic hit;
        hit = FALSE;
        for (int s = 0; s < ISSUE_QUEUE_SRC_REG_NUM; s++) begin
            hit |= sources[s].valid && sources[s].num == dest;
        end
        return hit;
    endfunction

    // Selection can precede speculative wakeup by several cycles. Keep the
    // producer searchable throughout that interval, including during a stall.
    always_comb begin
        searchable = pending & ~flushed;
        for (int w = 0; w < WAKEUP_WIDTH; w++) begin
            if (wakeup[w])
                searchable[wakeupPtr[w]] = FALSE;
        end
        nextPending = searchable;
        nextDestination = destination;
        for (int i = 0; i < DISPATCH_WIDTH; i++) begin
            if (dispatch[i]) begin
                nextPending[dispatchPtr[i]] = dstTag[i].valid;
                nextDestination[dispatchPtr[i]] = dstTag[i].num;
            end
        end
        if (rst)
            nextPending = '0;
    end

    always_ff @(posedge clk) begin
        pending <= nextPending;
        destination <= nextDestination;
    end

    always_comb begin
        for (int i = 0; i < DISPATCH_WIDTH; i++) begin
            for (int e = 0; e < ISSUE_QUEUE_ENTRY_NUM; e++) begin
                dependencies[i][e] = searchable[e] && MatchesSource(srcTag[i], destination[e]);
            end
            // Older lanes in this bundle have an IQ number but no registered tag yet.
            for (int j = 0; j < i; j++) begin
                if (dispatch[j] && dstTag[j].valid && MatchesSource(srcTag[i], dstTag[j].num))
                    dependencies[i][dispatchPtr[j]] = TRUE;
            end
        end
    end
endmodule : ProducerCAM
