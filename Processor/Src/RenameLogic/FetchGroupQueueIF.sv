// Copyright 2026 RSD contributors.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.

import BasicTypes::*;
import FetchUnitTypes::*;

interface FetchGroupQueueIF(input logic clk, rst);
    logic allocatable, allocate;
    FetchGroupIndexPath allocatedIndex;
    FetchGroupEntryPath writeData;

    FetchGroupIndexPath intReadIndex[INT_ISSUE_WIDTH];
    FetchGroupEntryPath intReadData[INT_ISSUE_WIDTH];
    FetchGroupIndexPath commitReadIndex;
    FetchGroupEntryPath commitReadData;

    modport FetchGroupQueue(
        input clk, rst, allocate, writeData, intReadIndex, commitReadIndex,
        output allocatable, allocatedIndex, intReadData, commitReadData
    );
    modport RenameStage(
        input allocatable, allocatedIndex,
        output allocate, writeData
    );
    modport IntegerIssueStage(output intReadIndex);
    modport IntegerRegisterReadStage(input intReadData);
    modport CommitStage(input commitReadData, output commitReadIndex);
endinterface
