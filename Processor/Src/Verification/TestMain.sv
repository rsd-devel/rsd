// Copyright 2019- RSD contributors.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.


`timescale 1ns/1ps

import DumperTypes::*;
import BasicTypes::*;
import CacheSystemTypes::*;
import MemoryTypes::*;
import PipelineTypes::*;
import RenameLogicTypes::*;
import SchedulerTypes::*;
import ActiveListIndexTypes::*;
import MicroOpTypes::*;
import LoadStoreUnitTypes::*;
import MemoryMapTypes::*;
import IO_UnitTypes::*;
import DebugTypes::*;


module TestMain #(
    parameter real CLOCK_PERIOD_NS = 16 // 62.5 MHz by default.
);

localparam STEP = CLOCK_PERIOD_NS / 2.0;
parameter HOLD = 2;
parameter SETUP = 2;
parameter WAIT = STEP*2-HOLD-SETUP;
parameter HOLD_PLUS_WAIT = HOLD + WAIT;

    //
    // Check compiler directives.
    //
    `ifdef RSD_SYNTHESIS
        initial begin
            $error("Wrong compiler directive: RSD_SYNTHESIS");
            $finish;
        end
    `endif

    `ifndef RSD_FUNCTIONAL_SIMULATION
        `ifndef RSD_POST_SYNTHESIS_SIMULATION
            initial begin
                $error("Neither RSD_FUNCTIONAL_SIMULATION nor RSD_POST_SYNTHESIS_SIMULATION is defined as a compiler directive.");
                $finish;
            end
        `endif
    `endif

    //
    // Functions
    //

    `ifdef RSD_FUNCTIONAL_SIMULATION
        `ifndef RSD_POST_SYNTHESIS_SIMULATION
            // RetirementRMTからコミット済の論理レジスタの値を得る
            task GetCommittedRegisterValue(
                input int commitNumInThisCycle,
                output DataPath regData[ LREG_NUM ]
            );
                int rollbackNum;
                PScalarRegNumPath phyRegNum[ LREG_NUM ];
                ActiveListIndexPath alHeadPtr;
                ActiveListEntry alHead;

                int tmpSelect;
                DataPath tmpRegData  [ ISSUE_WIDTH ];

                // Copy RMT to local variable.
                for( int i = 0; i < LREG_NUM; i++ ) begin
                    phyRegNum[i] = main.main.core.retirementRMT.regRMT.debugValue[i];
                end

                // Update RRMT
                alHeadPtr = main.main.core.activeList.headPtr;
                for( int i = 0; i < commitNumInThisCycle; i++ ) begin
                    alHead = main.main.core.activeList.activeList.debugValue[ alHeadPtr ];
                    if ( alHead.writeReg ) begin
                        phyRegNum[ alHead.logDstRegNum ] = alHead.phyDstRegNum.regNum;
                    end
                    alHeadPtr++;
                end

                // Get regData
                for( int i = 0; i < LSCALAR_NUM; i++ ) begin
                    regData[i] = main.main.core.registerFile.phyReg.debugValue[ phyRegNum[i] ];
                end
`ifdef RSD_MARCH_FP_PIPE
                for( int i = LSCALAR_NUM; i < LSCALAR_NUM + LSCALAR_FP_NUM; i++) begin
                    regData[i] = main.main.core.registerFile.phyFPReg.debugValue[ phyRegNum[i] ];
                end
`endif
            endtask
        `endif
    `endif

    // These parameters are passed as command line arguments.
    longint MAX_TEST_CYCLES;
    longint MAX_TEST_INSTRUCTIONS;
    longint MAX_NO_COMMIT_CYCLES;
    int SHOW_SERIAL_OUT;
    int ENABLE_PC_GOAL;
    int ENABLE_UART_INTERRUPTS;
    string TEST_CODE;
    string RSD_LOG_FILE;
    string REG_CSV_FILE;

`ifdef VERILATOR
    // Other simulators configure waveform recording through their run scripts.
    initial begin
        string waveLogFile;
        if ($value$plusargs("WAVE_LOG_FILE=%s", waveLogFile)) begin
            $dumpfile(waveLogFile);
            $dumpvars;
        end
    end
`endif

    string codeFileName;
    string regOutFileName;
    string serialDumpFileName;

    longint cycle;
    integer entry;

    integer dumpFlush; // A flag used for avoiding to dump flush more than once.
    string str;

    DataPath regData[ LREG_NUM ];

    longint numCommittedRISCV_Op;
    longint numCommittedMicroOp;
`ifndef RSD_DISABLE_DEBUG_REGISTER
    longint retiredInstructions = 0;
    longint retiredDecodeMisses = 0;
    longint retiredBackendMisses = 0;
    longint retiredPredictionMisses = 0;
`endif
    longint elapsedCycles;
    longint noCommitCycles;
    longint maxNoCommitCycles;
    logic committedThisCycle;
    string terminationReason;
    real realTmp;

    //
    // Source of clock and reset
    //
    logic clk, rst, rstOut;

    TestBenchClockGenerator #(
        .STEP(STEP)
    ) clkgen (
        .clk( clk ),
        .rst( rst ),
        .rstOut( rstOut )
    );

    //
    // Main module
    //
    LED_Path ledOut;
    LED_Path lastCommittedPC;
    DebugRegister debugRegister;
    logic rxd, txd;
    logic serialWE;
    SerialDataPath serialWriteData;

    Main_Zynq_Wrapper main(
        .clk_p( clk ),
        .clk_n ( ~clk ),
        .negResetIn( ~rst ),
        .posResetOut( rstOut ),
        .*
    );

`ifndef RSD_POST_SYNTHESIS_SIMULATION
`ifndef RSD_DISABLE_PERFORMANCE_COUNTER
    // Serialization also flushes Decode. Only count redirects due to a prediction.
    longint decodePredictionMisses;
    always @(posedge main.main.core.perfCounterIF.clk) begin
        if (main.main.core.perfCounterIF.rst)
            decodePredictionMisses <= 0;
        // Count a held redirect only when Rename accepts it.
        else if (main.main.core.perfCounterIF.branchPredMissDetectedOnDecode &&
                 !main.main.core.ctrlIF.rnStage.stall) begin
            for (int i = 0; i < DECODE_WIDTH; i++) begin
                if (main.main.core.idStage.insnFlushTriggering[i] && !main.main.core.idStage.insnInfo[i].isSerialized)
                    decodePredictionMisses <= decodePredictionMisses + 1;
            end
        end
    end
`endif
`endif

`ifdef RSD_FUNCTIONAL_SIMULATION
`ifndef RSD_POST_SYNTHESIS_SIMULATION
    // Simulation-only source controlled by UART DC1/DC3 when explicitly enabled.
    // The real PLIC handles delivery and claim/complete; no pending CSR is forced.
    ExternalInterruptRequestPath externalInterruptRequest = '0;
`endif
`endif

`ifdef RSD_SYNTHESIS_VIVADO
    always_comb begin
        debugRegister = main.debugRegister;
    end
`endif
    //
    // Dumpers
    //
    logic enableDumpKanata;
    logic enableDumpRegCSV;

    KanataDumper kanataDumper;
    RegisterFileHexDumper registerFileHexDumper;
    RegisterFileCSV_Dumper registerFileCSV_Dumper;
    SerialDumper serialDumper;


    //
    // Test Bench
    //
    initial begin

        // init variable
        dumpFlush = FALSE;
        numCommittedRISCV_Op = 0;
        numCommittedMicroOp = 0;
        elapsedCycles = 0;
        noCommitCycles = 0;
        maxNoCommitCycles = 0;
        terminationReason = "unexpected_finish";

        // settings
        if( !$value$plusargs( "MAX_TEST_CYCLES=%d", MAX_TEST_CYCLES ) ) begin
            MAX_TEST_CYCLES = 100;
        end
        if( !$value$plusargs( "MAX_TEST_INSTRUCTIONS=%d", MAX_TEST_INSTRUCTIONS ) ) begin
            MAX_TEST_INSTRUCTIONS = 0;
        end
        if( !$value$plusargs( "MAX_NO_COMMIT_CYCLES=%d", MAX_NO_COMMIT_CYCLES ) ) begin
            MAX_NO_COMMIT_CYCLES = 500;
        end
        if (MAX_TEST_CYCLES < 0 || MAX_TEST_INSTRUCTIONS < 0 ||
            MAX_NO_COMMIT_CYCLES <= 0 ||
            (MAX_TEST_CYCLES == 0 && MAX_TEST_INSTRUCTIONS == 0)) begin
            $fatal(1, "Invalid simulation limits.");
        end
        if( !$value$plusargs( "TEST_CODE=%s", TEST_CODE ) ) begin
            TEST_CODE = "Verification/TestCode/C/Fibonacci";
        end
        if( !$value$plusargs( "SHOW_SERIAL_OUT=%d", SHOW_SERIAL_OUT ) ) begin
            SHOW_SERIAL_OUT = 0;
        end
        if( !$value$plusargs( "ENABLE_PC_GOAL=%d", ENABLE_PC_GOAL ) ) begin
            ENABLE_PC_GOAL = 1;
        end
        if (!$value$plusargs("ENABLE_UART_INTERRUPTS=%d", ENABLE_UART_INTERRUPTS))
            ENABLE_UART_INTERRUPTS = 0;
        if (ENABLE_UART_INTERRUPTS != 0 && ENABLE_UART_INTERRUPTS != 1)
            $fatal(1, "ENABLE_UART_INTERRUPTS must be 0 or 1.");
`ifdef RSD_POST_SYNTHESIS_SIMULATION
        if (ENABLE_UART_INTERRUPTS)
            $fatal(1, "UART interrupt stimulus requires RTL simulation.");
`endif

        enableDumpKanata = FALSE;
        if( $value$plusargs( "RSD_LOG_FILE=%s", RSD_LOG_FILE ) ) begin
            enableDumpKanata = TRUE;
            kanataDumper = new;
            kanataDumper.Open( RSD_LOG_FILE );
        end

        enableDumpRegCSV = FALSE;
        if( $value$plusargs( "REG_CSV_FILE=%s", REG_CSV_FILE ) ) begin
            enableDumpRegCSV = TRUE;
            registerFileCSV_Dumper = new;
            registerFileCSV_Dumper.Open( REG_CSV_FILE );
        end

        codeFileName = { TEST_CODE, "/", "code.hex" };
        regOutFileName = { TEST_CODE, "/", "reg.out.hex" };
        serialDumpFileName = { TEST_CODE, "/", "serial.out.txt" };

        serialDumper = new;
        serialDumper.Init();

        // Initialize memory
        #STEP;
        `ifdef RSD_FUNCTIONAL_SIMULATION
            `ifndef RSD_POST_SYNTHESIS_SIMULATION
                // Fill memory with dummy data 
                // see InitializedBlockRAM module in Primitives/RAM.sv in details
                main.main.memory.body.FillDummyData();


                // ファイル内容は物理メモリ空間の先頭から連続して展開される
                // ファイル先頭 64KB は ROM とみなされ，残りが RAM の空間に展開される
                //   Physical 0x0_0000 - 0x0_ffff -> Logical 0x0000_0000 - 0x0000_ffff: ROM (64KB)
                //   Physical 0x1_0000 - 0x4_ffff -> Logical 0x8000_0000 - 0x8003_ffff: RAM (256KB)
                // たとえば 128KB のファイルの場合，
                // 先頭 64KB は 論理空間の 0x0000_0000 - 0x0000_FFFF に，
                // 後続 64KB は 論理空間の 0x8000_0000 - 0x8000_FFFF に展開されることになる
                main.main.memory.body.InitializeMemory(codeFileName);
            `endif
        `endif

        //
        // Simulation body
        //
        @(negedge rstOut);
        for( cycle = 0; ; cycle++ ) begin
            if (SHOW_SERIAL_OUT == 0 && (clkgen.kanataCycle < 10000 || clkgen.kanataCycle % 10000 == 0)) begin
                $display( "%d cycle %d KanataCycle %tps", clkgen.cycle, clkgen.kanataCycle, $time );
            end

            @(posedge clk);
`ifndef RSD_POST_SYNTHESIS_SIMULATION
            // Sample the bundle retiring on this edge, before the active-list head advances.
            // Its fetch-group PC and updated retirement map are available after the edge.
`ifdef RSD_FUNCTIONAL_SIMULATION
            if (enableDumpRegCSV)
                registerFileCSV_Dumper.ProceedCycle();
`endif
            committedThisCycle = FALSE;
            for (int i = 0; i < COMMIT_WIDTH; i++) begin
                if (main.main.core.cmStage.commit[i]) begin
                    committedThisCycle = TRUE;
                    numCommittedMicroOp++;
                    if (main.main.core.cmStage.alReadData[i].last)
                        numCommittedRISCV_Op++;
`ifdef RSD_FUNCTIONAL_SIMULATION
                    if (enableDumpRegCSV) begin
                        GetCommittedRegisterValue(i, regData);
                        registerFileCSV_Dumper.Dump(main.main.core.cmStage.alReadData[i].pc, regData);
                    end
`endif
                end
            end
`endif
            #HOLD_PLUS_WAIT;

`ifdef RSD_FUNCTIONAL_SIMULATION
`ifndef RSD_POST_SYNTHESIS_SIMULATION
            // DC1 (0x11) asserts source 1; DC3 (0x13) deasserts it. Consume
            // these commands only in opted-in tests; otherwise preserve all bytes.
            if (ENABLE_UART_INTERRUPTS && serialWE &&
                (serialWriteData[7:0] == 8'h11 || serialWriteData[7:0] == 8'h13))
                externalInterruptRequest[0] = serialWriteData[7:0] == 8'h11;
            else
`endif
`endif
                serialDumper.CheckSignal( serialWE, serialWriteData, SHOW_SERIAL_OUT );

            // Dump RSD.log for Kanata
            if ( enableDumpKanata ) begin
                kanataDumper.DumpCycle( debugRegister );
            end

`ifndef RSD_DISABLE_DEBUG_REGISTER
            // Read the head and entries from the snapshot of the same retirement edge.
            for (int i = 0; i < COMMIT_WIDTH; i++) begin
                if (debugRegister.cmReg[i].retiredInsn) begin
                    ActiveListDebugRegister entry;
                    entry = debugRegister.activeList[(int'(debugRegister.activeListHeadPtr) + i) % ACTIVE_LIST_ENTRY_NUM];
                    retiredInstructions++;
                    if (entry.decodePredMiss) retiredDecodeMisses++;
                    if (entry.execPredMiss) retiredBackendMisses++;
                    if (entry.decodePredMiss || entry.execPredMiss) retiredPredictionMisses++;
                end
            end
`endif

            elapsedCycles++;
`ifdef RSD_POST_SYNTHESIS_SIMULATION
            committedThisCycle = FALSE;
            for (int i = 0; i < COMMIT_WIDTH; i++) begin
                if (debugRegister.cmReg[i].commit) begin
                    committedThisCycle = TRUE;
                    numCommittedMicroOp++;
                    if (debugRegister.cmReg[i].opId.mid == 0)
                        numCommittedRISCV_Op++;
                end
            end
`endif

            // Start monitoring at reset release, including the first fetch.
            noCommitCycles = committedThisCycle ? 0 : noCommitCycles + 1;
            if (noCommitCycles > maxNoCommitCycles)
                maxNoCommitCycles = noCommitCycles;
            if (noCommitCycles > MAX_NO_COMMIT_CYCLES) begin
                terminationReason = "no_commit_limit";
                break;
            end

            // A goal reached on the budget boundary still completes the test.
            lastCommittedPC = ledOut;
            if ( ENABLE_PC_GOAL != 0 && lastCommittedPC == PC_GOAL[LED_WIDTH-1:0] ) begin
                // lastCommittedPC は 16bit 分しか外に出てきていないので，下位で判定しておく
                terminationReason = "pc_goal";
                $display( "PC reached PC_GOAL: %08x", PC_GOAL );
                break;
            end
            if (MAX_TEST_INSTRUCTIONS > 0 && numCommittedRISCV_Op >= MAX_TEST_INSTRUCTIONS) begin
                terminationReason = "instruction_limit";
                break;
            end
            if (MAX_TEST_CYCLES > 0 && elapsedCycles >= MAX_TEST_CYCLES) begin
                terminationReason = "cycle_limit";
                break;
            end

        end

        // Close Dumper
        serialDumper.DumpToFile( serialDumpFileName );
        if ( enableDumpKanata ) kanataDumper.Close();
        if ( enableDumpRegCSV ) registerFileCSV_Dumper.Close();

        // Simulation Result
        $display("Num of I$ misses: %d", debugRegister.perfCounter.numIC_Miss);
        $display("Num of D$ load misses: %d", debugRegister.perfCounter.numLoadMiss);
        $display("Num of D$ store misses: %d", debugRegister.perfCounter.numStoreMiss);
        $display("Num of memory dependency prediction misses: %d", debugRegister.perfCounter.numMemDepPredMiss);
        $display("Num of store-load-forwarding misses: %d", debugRegister.perfCounter.numStoreLoadForwardingFail);
        $display("Num of branch prediction misses: %d", debugRegister.perfCounter.numBranchPredMiss);
        $display("Num of branch prediction misses detected on decode: %d", debugRegister.perfCounter.numBranchPredMissDetectedOnDecode);
`ifndef RSD_POST_SYNTHESIS_SIMULATION
`ifndef RSD_DISABLE_PERFORMANCE_COUNTER
        if (numCommittedRISCV_Op > 0) begin
            longint misses;
            misses = decodePredictionMisses + longint'(debugRegister.perfCounter.numBranchPredMiss);
            $display("Branch prediction misses: %0d (%0d decode, %0d backend, %.4f MPKI)",
                     misses, decodePredictionMisses, debugRegister.perfCounter.numBranchPredMiss,
                     1000.0 * misses / numCommittedRISCV_Op);
        end
`endif
`endif

`ifndef RSD_DISABLE_DEBUG_REGISTER
        if (retiredInstructions > 0) begin
            real mpkiScale;
            mpkiScale = 1000.0 / retiredInstructions;
            $display("Retired prediction misses: %0d (%0d decode, %0d backend, %.4f MPKI)",
                     retiredPredictionMisses, retiredDecodeMisses, retiredBackendMisses,
                     retiredPredictionMisses * mpkiScale);
            $display("Retired prediction MPKI: %.4f decode, %.4f backend, %.4f total",
                     retiredDecodeMisses * mpkiScale, retiredBackendMisses * mpkiScale,
                     retiredPredictionMisses * mpkiScale);
        end
`endif
        $display( "Num of committed RISC-V-ops: %d", numCommittedRISCV_Op );
        $display( "Num of committed micro-ops: %d", numCommittedMicroOp );
        if ( elapsedCycles != 0 ) begin
            realTmp = elapsedCycles;
            $display( "IPC (RISC-V instruction): %f", numCommittedRISCV_Op / realTmp );
            $display( "IPC (micro-op): %f", numCommittedMicroOp / realTmp );
        end
        $display("Elapsed cycles: %0d", elapsedCycles);
        $display("Max consecutive no-commit cycles: %0d", maxNoCommitCycles);
        $display("Simulation result: %s", terminationReason);


        `ifdef RSD_FUNCTIONAL_SIMULATION
            `ifndef RSD_POST_SYNTHESIS_SIMULATION
                // The retirement map already includes the retirement reported by the PC monitor.
                GetCommittedRegisterValue(0, regData);
                registerFileHexDumper = new;
                registerFileHexDumper.Open( regOutFileName );
                registerFileHexDumper.Dump( lastCommittedPC, regData );
                registerFileHexDumper.Close();
            `endif
        `endif

        // Cycle-only settings remain supported for unmigrated external tests.
        if (!(terminationReason == "pc_goal" ||
            (ENABLE_PC_GOAL == 0 && (terminationReason == "instruction_limit" ||
                (MAX_TEST_INSTRUCTIONS == 0 && terminationReason == "cycle_limit"))))) begin
            $fatal(1, "Simulation failed: %s", terminationReason);
        end
        $finish;

    end

endmodule
