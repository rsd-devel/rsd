// Copyright 2019- RSD contributors.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.

import BasicTypes::*;
import SchedulerTypes::*;

module TestProducerCAM;
    bit clk, rst;
    logic dispatch[DISPATCH_WIDTH];
    IssueQueueIndexPath dispatchPtr[DISPATCH_WIDTH];
    SchedulerSrcTag srcTag[DISPATCH_WIDTH];
    SchedulerRegTag dstTag[DISPATCH_WIDTH];
    logic wakeup[WAKEUP_WIDTH];
    IssueQueueIndexPath wakeupPtr[WAKEUP_WIDTH];
    IssueQueueOneHotPath flushed, dependencies[DISPATCH_WIDTH];

    ProducerCAM dut(.*);

    task automatic Tick();
        #5 clk = 1;
        #5 clk = 0;
    endtask

    task automatic Check(input int lane, input IssueQueueOneHotPath expected);
        #1;
        if (dependencies[lane] !== expected)
            $fatal(1, "lane %0d expected %h, got %h", lane, expected, dependencies[lane]);
    endtask

    localparam int LAST = DISPATCH_WIDTH - 1;
    localparam SchedulerRegTag A = '{num:PRegNumPath'(1), valid:TRUE};
    localparam SchedulerRegTag B = '{num:PRegNumPath'(2), valid:TRUE};

    initial begin
        rst = TRUE;
        flushed = '0;
        foreach (dispatch[i]) begin
            dispatch[i] = FALSE;
            dispatchPtr[i] = '0;
            srcTag[i] = '0;
            dstTag[i] = '0;
        end
        foreach (wakeup[i]) begin
            wakeup[i] = FALSE;
            wakeupPtr[i] = '0;
        end
        Tick();
        rst = FALSE;

        // Only younger lanes can depend on a producer in the current group.
        dispatch[0] = TRUE;
        dstTag[0] = A;
        srcTag[0][0] = A;
        Check(0, '0);
        if (LAST > 0) begin
            srcTag[LAST][0] = A;
            Check(LAST, 1);
        end
        Tick();
        dispatchPtr[0] = 1;
        dstTag[0] = B;
        Tick();
        dispatch[0] = FALSE;
        srcTag[0][1] = B;
        repeat (3) Tick();
        Check(0, 3);
        srcTag[0][1].valid = FALSE;
        Check(0, 1);
        srcTag[0][1] = B;
`ifdef RSD_MARCH_FP_PIPE
        srcTag[0][1].num.isFP = TRUE;
        Check(0, 1);
        srcTag[0][1] = B;
`endif

        // A consumer arriving on the wakeup cycle must not wait for a second wakeup.
        wakeup[0] = TRUE;
        wakeupPtr[0] = 0;
        Check(0, 2);
        Tick();
        wakeup[0] = FALSE;
        Check(0, 2);

        // Squash slot 1 and reuse the same physical destination in slot 0.
        flushed = 2;
        Check(0, '0);
        Tick();
        flushed = '0;
        dstTag[0] = B;
        dispatchPtr[0] = 0;
        dispatch[0] = TRUE;
        Tick();
        dispatch[0] = FALSE;
        Check(0, 1);
        rst = TRUE;
        Tick();
        rst = FALSE;
        Check(0, '0);
        $display("TestProducerCAM passed");
        $finish;
    end
endmodule
