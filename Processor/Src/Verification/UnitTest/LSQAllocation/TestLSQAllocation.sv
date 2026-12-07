// Copyright 2026- RSD contributors.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.

`timescale 1ns/1ps
import BasicTypes::*;
import LoadStoreUnitTypes::*;
import MicroOpTypes::*;

module TestLSQAllocation;
    localparam RenameLaneMask FIRST = 1;
    localparam RenameLaneMask LAST = FIRST << (RENAME_WIDTH-1);

    logic clk = FALSE;
    logic rst = TRUE;
    logic rstStart = TRUE;
    DecodeStageIF prev(.*);
    RenameStageIF port(.*);
    RenameLogicIF renameLogic(.*);
    ActiveListIF activeList(.*);
    FetchGroupQueueIF fetchGroupQueue(.*);
    SchedulerIF scheduler(.*);
    LoadStoreUnitIF loadStoreUnit(.*);
    RecoveryManagerIF recovery(.*);
    ControllerIF ctrl(.*);
    DebugIF debug(.*);

    RenameStage renameStage(.*);
    LoadQueue loadQueue(.port(loadStoreUnit), .recovery(recovery));
    StoreQueue storeQueue(.port(loadStoreUnit), .recovery(recovery));
    LoadStoreUnit lsu(.port(loadStoreUnit), .ctrl(ctrl));
    Controller controller(.port(ctrl), .debug(debug));

    task automatic Tick;
        #2; clk = TRUE;
        #2; clk = FALSE;
        #2;
    endtask

    // Decode packs valid lanes from lane zero. Fill gaps before memory requests
    // with integer operations and leave the Zaamo flag set on trailing invalid lanes.
    task automatic Present(input RenameLaneMask loads, stores, input RenameLaneMask integers = '0);
        for (int i = 0; i < RENAME_WIDTH; i++) begin
            prev.nextStage[i] = '0;
            prev.nextStage[i].valid = ((loads | stores | integers) >> i) != '0;
            prev.nextStage[i].isLoad = loads[i] && !stores[i];
            prev.nextStage[i].isStore = stores[i] && !loads[i];
            prev.nextStage[i].isZaamo = (loads[i] && stores[i]) || !prev.nextStage[i].valid;
            prev.nextStage[i].opInfo.mopType = (loads[i] || stores[i]) ? MOP_TYPE_MEM : MOP_TYPE_INT;
            prev.nextStage[i].opInfo.serialized = loads[i] && stores[i];
            if (loads[i] && !stores[i])
                prev.nextStage[i].opInfo.mopSubType.memType = MEM_MOP_TYPE_LOAD;
            else if (stores[i] && !loads[i])
                prev.nextStage[i].opInfo.mopSubType.memType = MEM_MOP_TYPE_STORE;
            else if (prev.nextStage[i].isZaamo)
                prev.nextStage[i].opInfo.mopSubType.memType = MEM_MOP_TYPE_ZAAMO;
        end
        Tick();
        for (int i = 0; i < RENAME_WIDTH; i++)
            prev.nextStage[i] = '0;
    endtask

    task automatic Check(input RenameLaneMask loads, stores, input logic lqFits, sqFits,
                         input RenameLaneMask integers = '0, input logic waitForDrain = FALSE);
        logic advance;
        #1;
        if (loadStoreUnit.loadQueueRequestCount !== $countones(loads) ||
            loadStoreUnit.storeQueueRequestCount !== $countones(stores))
            $fatal(1, "Incorrect Rename queue counts for loads=%b stores=%b", loads, stores);
        advance = lqFits && sqFits && !waitForDrain && !loadStoreUnit.busyInRecovery &&
            scheduler.allocatable && fetchGroupQueue.allocatable;
        if (fetchGroupQueue.allocate !== (advance && (|(loads | stores | integers))))
            $fatal(1, "Incorrect fetch group allocation");
        if (loadStoreUnit.loadQueueAllocatable !== lqFits ||
            loadStoreUnit.storeQueueAllocatable !== sqFits ||
            ctrl.rnStage.stall !== !advance)
            $fatal(1, "Incorrect admission: loads=%b stores=%b expected LQ/SQ/stall=%b%b%b got %b%b%b",
                   loads, stores, lqFits, sqFits, !advance, loadStoreUnit.loadQueueAllocatable,
                   loadStoreUnit.storeQueueAllocatable, ctrl.rnStage.stall);
        for (int i = 0; i < RENAME_WIDTH; i++) begin
            if (activeList.pushTail[i] !== (advance && (((loads | stores | integers) >> i) != '0)))
                $fatal(1, "Incorrect Active List push on lane %0d", i);
            if (scheduler.allocate[i] !== activeList.pushTail[i])
                $fatal(1, "IQ and Active List allocations differ on lane %0d", i);
            if (activeList.pushTail[i] &&
                (activeList.pushedTailData[i].isLoad !== (loads[i] && !stores[i]) ||
                 activeList.pushedTailData[i].isStore !== (stores[i] && !loads[i]) ||
                 activeList.pushedTailData[i].isZaamo !== (loads[i] && stores[i])))
                $fatal(1, "Incorrect Active List classification: lane %0d, loads=%b stores=%b", i, loads, stores);
            if (loadStoreUnit.allocateLoadQueue[i] !== (advance && loads[i]) ||
                loadStoreUnit.allocateStoreQueue[i] !== (advance && stores[i]))
                $fatal(1, "Incorrect allocation: lane %0d, loads=%b stores=%b", i, loads, stores);
        end
    endtask

    task automatic Accept(input RenameLaneMask loads, stores, input RenameLaneMask integers = '0);
        Present(loads, stores, integers);
        Check(loads, stores, TRUE, TRUE, integers);
        Tick();
    endtask

    task automatic ReleaseHead(input logic load, store);
        loadStoreUnit.releaseLoadQueue = load;
        loadStoreUnit.releaseLoadQueueEntryNum = load;
        loadStoreUnit.releaseStoreQueueHead = store;
        loadStoreUnit.releaseStoreQueueHeadEntryNum = store;
        Tick();
        loadStoreUnit.releaseLoadQueue = FALSE;
        loadStoreUnit.releaseLoadQueueEntryNum = '0;
        loadStoreUnit.releaseStoreQueueHead = FALSE;
        loadStoreUnit.releaseStoreQueueHeadEntryNum = '0;
    endtask

    initial begin
        prev.nextRedirect = '0;
        for (int i = 0; i < RENAME_WIDTH; i++)
            prev.nextStage[i] = '0;
        renameLogic.allocatable = TRUE;
        activeList.allocatable = TRUE;
        activeList.validEntryNum = '0;
        fetchGroupQueue.allocatable = TRUE;
        fetchGroupQueue.allocatedIndex = '0;
        scheduler.allocatable = TRUE;
        ctrl.cmStageFlushUpper = FALSE;
        recovery.toRecoveryPhase = FALSE;
        loadStoreUnit.busyInRecovery = FALSE;
        loadStoreUnit.releaseLoadQueue = FALSE;
        loadStoreUnit.releaseLoadQueueEntryNum = '0;
        loadStoreUnit.releaseStoreQueueHead = FALSE;
        loadStoreUnit.releaseStoreQueueHeadEntryNum = '0;
        for (int i = 0; i < LOAD_ISSUE_WIDTH; i++)
            loadStoreUnit.executeLoad[i] = FALSE;
        for (int i = 0; i < STORE_ISSUE_WIDTH; i++) begin
            loadStoreUnit.executeStore[i] = FALSE;
            loadStoreUnit.searchLoadQueue[i] = FALSE;
        end
        Tick();
        rst = FALSE;
        rstStart = FALSE;

        // Reach the usable boundary with a single request in the last lane.
        repeat (STORE_QUEUE_ENTRY_NUM-2)
            Accept('0, LAST);
        if (RENAME_WIDTH > 1) begin
            Present('0, FIRST | LAST);
            Check('0, FIRST | LAST, TRUE, FALSE);
            ctrl.cmStageFlushUpper = TRUE;
            Tick();
            ctrl.cmStageFlushUpper = FALSE;
        end
        Accept('0, FIRST);

        // A serialized AMO waits beyond the first free slot until all older stores drain.
        Present(FIRST, FIRST);
        Check(FIRST, FIRST, TRUE, FALSE);
        Tick();
        ReleaseHead(FALSE, TRUE);
        Check(FIRST, FIRST, TRUE, TRUE, '0, TRUE);
        repeat (STORE_QUEUE_ENTRY_NUM-2)
            ReleaseHead(FALSE, TRUE);
        Check(FIRST, FIRST, TRUE, TRUE);
        Tick();
        ReleaseHead(TRUE, TRUE);
        Tick();

        Accept(FIRST, '0);
        Accept('0, FIRST);
        repeat (LOAD_QUEUE_ENTRY_NUM-2)
            Accept(LAST, '0);
        Accept('0, '0, FIRST);
        Accept('0, '0); // Even with isZaamo set, invalid lanes consume no slots.

        // Retry a held load after a slot is freed, including unrelated stalls.
        Present(FIRST, '0);
        Check(FIRST, '0, FALSE, TRUE);
        ReleaseHead(TRUE, FALSE);
        scheduler.allocatable = FALSE;
        Check(FIRST, '0, TRUE, TRUE);
        Tick();
        scheduler.allocatable = TRUE;
        fetchGroupQueue.allocatable = FALSE;
        Check(FIRST, '0, TRUE, TRUE);
        Tick();
        fetchGroupQueue.allocatable = TRUE;
        loadStoreUnit.busyInRecovery = TRUE;
        Check(FIRST, '0, TRUE, TRUE);
        Tick();
        loadStoreUnit.busyInRecovery = FALSE;
        Check(FIRST, '0, TRUE, TRUE);
        Tick();

        if (RENAME_WIDTH > 1) begin
            ReleaseHead(TRUE, TRUE);
            Present('1, '0);
            Check('1, '0, FALSE, TRUE);
            ctrl.cmStageFlushUpper = TRUE;
            Tick();
            ctrl.cmStageFlushUpper = FALSE;
            Accept(FIRST, LAST);
        end

        // A full-width group must fit exactly when that many usable slots remain.
        if (LOAD_QUEUE_ENTRY_NUM > RENAME_WIDTH) begin
            repeat (RENAME_WIDTH)
                ReleaseHead(TRUE, FALSE);
            Accept('1, '0);
            Present(FIRST, '0);
            Check(FIRST, '0, FALSE, TRUE);
        end

        $display("LSQAllocation PASS (rename width %0d)", RENAME_WIDTH);
        $finish;
    end
endmodule
