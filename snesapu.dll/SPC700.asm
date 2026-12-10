;===================================================================================================
;Program:    SNES SPC700 Sound Processing Unit (SPU) Emulator
;Platform:   Intel 80386
;Programmer: Anti Resonance (Alpha-II Productions), sunburst (degrade-factory)
;
;Thanks to Michael Abrash.  It was reading the Graphics Programming Black Book that gave me the
;idea and inspiration to write this in the first place.
;
;"SNES" and "Super Nintendo Entertainment System" are trademarks of Nintendo Co., Limited and its
;subsidiary companies.
;
;This program is free software; you can redistribute it and/or modify it under the terms of the
;GNU General Public License as published by the Free Software Foundation; either version 2 of
;the License, or (at your option) any later version.
;
;This program is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY;
;without even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.
;See the GNU General Public License for more details.
;
;You should have received a copy of the GNU General Public License along with this program;
;if not, write to the Free Software Foundation, Inc.
;59 Temple Place - Suite 330, Boston, MA  02111-1307, USA.
;
;                                                   Copyright (C) 1999-2008 Alpha-II Productions
;                                                   Copyright (C) 2003-2026 degrade-factory
;
;List of users and dates who/when modified this file:
;   - degrade-factory in 2026-11-26
;===================================================================================================

%ifdef WIN64
    CPU     X64
    BITS    64
%else
    CPU     386
    BITS    32
%endif

;===================================================================================================
;Header files

%include "macro.inc"
%include "DSP.inc"
%include "APU.inc"
%define INTERNAL
%include "SPC700.inc"


;===================================================================================================
;Equates

    ;Clock cycles per operation -----------------
    T64_CYC     EQU 384                                                         ;64kHz timer clock divisor
    T8_CYC      EQU (8*T64_CYC)                                                 ;8kHz timer clock divisor

    ;Cleanup options ----------------------------
    na          EQU  0                                                          ;Option is not applicable to this instruction
    WD          EQU  001b                                                       ;Instruction writes to direct page
    RD          EQU  010b                                                       ;Instruction reads from direct page
    WD16        EQU  101b                                                       ;Instruction writes 16 bits to direct page
    RD16        EQU  110b                                                       ;Instruction reads 16 bits from direct page
    WA          EQU 1001b                                                       ;Instruction writes to absolute address
    RA          EQU 1010b                                                       ;Instruction reads from absolute address

    ;Registers ----------------------------------
    %define PC      SI                                                          ;Intel equivilants to SPC registers
    %define A       AL
    %define Y       AH
    %define YA      AX
    %define X       CH
    %define PS      DL
    %define S       PDI                                                         ;NOTE: Alias of RAM below.  Same physical register, used
                                                                                ; by stack opcodes where "S" reads more naturally.

    ;Pointers -----------------------------------
    ;These always hold a genuine memory address, so they're built on the PAX/PBX/... aliases (see
    ; x86.inc/x64.inc): plain EBX/ESI/EDI here would silently truncate to 32 bits on x64.
    %define OP1     PSI                                                         ;First instruction operand
    %define OP2     PSI+1                                                       ;Second instruction operand
    %define DPI     PBX                                                         ;Direct Page Index
    %define ABSL    PBX                                                         ;Absolute Location
    %define RAM     PDI                                                         ;64K RAM

;===================================================================================================
;Structures

;The flags are split up into eight dwords, with the flag being stored in each field's own first byte
; (i.e. at offset+0, matching the field's own label).
;
;On x86, P's storage doubles as the pre-port baseline's packed-pointer trick, UNCHANGED: the byte
; immediately after P's own flag byte is never independently written (Opc20/Opc40/ExpPSW only ever
; touch P's own byte), so [PSW+P-1], read as a dword once RAM has been OR'd into it (FixSPC), stays a
; live pointer to the current Direct Page for the rest of the loaded session -- P's own 0/1 value
; occupies just its one byte within that window (bit 8-15 of the dword), so flipping it alone already
; shifts the reconstructed pointer by 100h, no extra bookkeeping required anywhere P changes.
;
;On x64 a real pointer doesn't fit in this byte-aligned window, so P stays a plain 0/1 flag there, and
; the Direct Page pointer is instead resolved fresh from RAM/[PSW+P] every time it is needed (see DPBase,
; used by Ldp/Ldp2/LX/LY) -- no separate variable to keep in sync at every site P can change.

STRUC SPCFlags
        resb    1
    CF  resb    4                                                               ;Carry (Called CF because MASM and TASM32 reserved C)
    Z   resb    4                                                               ;Zero
    I   resb    4                                                               ;Interrupts Enabled (unused in the SNES)
    H   resb    4                                                               ;Half-Carry
    B   resb    4                                                               ;Software Break
    P   resb    4                                                               ;Direct Page selector (see note above)
    V   resb    4                                                               ;Integer Overflow
    N   resb    3                                                               ;Negative
ENDSTRUC

STRUC MemMap
    dp0             resb    0F0h                                                ;Direct Page 0
        testReg     resb    1                                                   ;   Test register (no use)
        control     resb    1                                                   ;   Control register
        dspAddr     resb    1                                                   ;   DSP Address
        dspData     resb    1                                                   ;   DSP Data
        port0       resb    1                                                   ;   Port 0
        port1       resb    1                                                   ;   Port 1
        port2       resb    1                                                   ;   Port 2
        port3       resb    1                                                   ;   Port 3
                    resb    1                                                   ;   unused
                    resb    1                                                   ;   unused
        t0          resb    1                                                   ;   Timer 0
        t1          resb    1                                                   ;   Timer 1
        t2          resb    1                                                   ;   Timer 2
        c0          resb    1                                                   ;   Counter 0
        c1          resb    1                                                   ;   Counter 1
        c2          resb    1                                                   ;   Counter 2

    dp1             resb    100h                                                ;Direct Page 1
    gp              resb    0FD00h                                              ;General Pages 2-254
    up              resb    0C0h                                                ;Uppermost Page 255
        ipl         resb    040h                                                ;   Program used to transfer memory
ENDSTRUC

;===================================================================================================
;Data

%ifndef WIN32
SECTION .data ALIGN=256
%else
SECTION .data ALIGN=32
%endif

                                                                                ;The 64 bytes of ROM in the IPL region
    iplROM      DB 0CDh,0EFh,0BDh,0E8h,000h,0C6h,01Dh,0D0h,0FCh,08Fh,0AAh,0F4h,08Fh,0BBh,0F5h,078h
                DB 0CCh,0F4h,0D0h,0FBh,02Fh,019h,0EBh,0F4h,0D0h,0FCh,07Eh,0F4h,0D0h,00Bh,0E4h,0F5h
                DB 0CBh,0F4h,0D7h,000h,0FCh,0D0h,0F3h,0ABh,001h,010h,0EFh,07Eh,0F4h,010h,0EBh,0BAh
                DB 0F6h,0DAh,000h,0BAh,0F4h,0C4h,0F4h,0DDh,05Dh,0D0h,0DBh,01Fh,000h,000h,0C0h,0FFh

    opcOfs      PTRTAB Opc00,Opc01,Opc02,Opc03,Opc04,Opc05,Opc06,Opc07,Opc08,Opc09,Opc0A,Opc0B,Opc0C,Opc0D,Opc0E,Opc0F
                PTRTAB Opc10,Opc11,Opc12,Opc13,Opc14,Opc15,Opc16,Opc17,Opc18,Opc19,Opc1A,Opc1B,Opc1C,Opc1D,Opc1E,Opc1F
                PTRTAB Opc20,Opc21,Opc22,Opc23,Opc24,Opc25,Opc26,Opc27,Opc28,Opc29,Opc2A,Opc2B,Opc2C,Opc2D,Opc2E,Opc2F
                PTRTAB Opc30,Opc31,Opc32,Opc33,Opc34,Opc35,Opc36,Opc37,Opc38,Opc39,Opc3A,Opc3B,Opc3C,Opc3D,Opc3E,Opc3F
                PTRTAB Opc40,Opc41,Opc42,Opc43,Opc44,Opc45,Opc46,Opc47,Opc48,Opc49,Opc4A,Opc4B,Opc4C,Opc4D,Opc4E,Opc4F
                PTRTAB Opc50,Opc51,Opc52,Opc53,Opc54,Opc55,Opc56,Opc57,Opc58,Opc59,Opc5A,Opc5B,Opc5C,Opc5D,Opc5E,Opc5F
                PTRTAB Opc60,Opc61,Opc62,Opc63,Opc64,Opc65,Opc66,Opc67,Opc68,Opc69,Opc6A,Opc6B,Opc6C,Opc6D,Opc6E,Opc6F
                PTRTAB Opc70,Opc71,Opc72,Opc73,Opc74,Opc75,Opc76,Opc77,Opc78,Opc79,Opc7A,Opc7B,Opc7C,Opc7D,Opc7E,Opc7F
                PTRTAB Opc80,Opc81,Opc82,Opc83,Opc84,Opc85,Opc86,Opc87,Opc88,Opc89,Opc8A,Opc8B,Opc8C,Opc8D,Opc8E,Opc8F
                PTRTAB Opc90,Opc91,Opc92,Opc93,Opc94,Opc95,Opc96,Opc97,Opc98,Opc99,Opc9A,Opc9B,Opc9C,Opc9D,Opc9E,Opc9F
                PTRTAB OpcA0,OpcA1,OpcA2,OpcA3,OpcA4,OpcA5,OpcA6,OpcA7,OpcA8,OpcA9,OpcAA,OpcAB,OpcAC,OpcAD,OpcAE,OpcAF
                PTRTAB OpcB0,OpcB1,OpcB2,OpcB3,OpcB4,OpcB5,OpcB6,OpcB7,OpcB8,OpcB9,OpcBA,OpcBB,OpcBC,OpcBD,OpcBE,OpcBF
                PTRTAB OpcC0,OpcC1,OpcC2,OpcC3,OpcC4,OpcC5,OpcC6,OpcC7,OpcC8,OpcC9,OpcCA,OpcCB,OpcCC,OpcCD,OpcCE,OpcCF
                PTRTAB OpcD0,OpcD1,OpcD2,OpcD3,OpcD4,OpcD5,OpcD6,OpcD7,OpcD8,OpcD9,OpcDA,OpcDB,OpcDC,OpcDD,OpcDE,OpcDF
                PTRTAB OpcE0,OpcE1,OpcE2,OpcE3,OpcE4,OpcE5,OpcE6,OpcE7,OpcE8,OpcE9,OpcEA,OpcEB,OpcEC,OpcED,OpcEE,OpcEF
                PTRTAB OpcF0,OpcF1,OpcF2,OpcF3,OpcF4,OpcF5,OpcF6,OpcF7,OpcF8,OpcF9,OpcFA,OpcFB,OpcFC,OpcFD,OpcFE,OpcFF
    fncOfs      PTRTAB Func0,Func1,Func2,Func3,Func4,Func5,Func6,Func7,Func8,Func9,FuncA,FuncB,FuncC,FuncD,FuncE,FuncF
                PTRTAB FuncZ

    scrAsmSkip  DD 4    ; #[NUM]
                DD 1    ; [PORT]
                DD 1    ; i[PORT]
                DD 1    ; o[PORT]
                DD 1    ; w[WORK]
                DD 1    ; x[XRAM]
                DD 2    ; r(b)[RAM]
                DD 2    ; rw[RAM]
                DD 2    ; rd[RAM]
                DD 4    ; d(b)[DATA]
                DD 4    ; dw[DATA]
                DD 4    ; dd[DATA]
                DD 2    ; l[LABEL]
                DD 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0


;===================================================================================================
;Variables

%ifndef WIN32
SECTION .bss ALIGN=256
%else
SECTION .bss ALIGN=64
%endif

    extraRAM    resb    64                                                      ;Memory used for writes when ROM reading is enabled

    outPort     resb    4                                                       ;Out port values
    inPortCp    resb    4                                                       ;In port copies
    outPortCp   resb    4                                                       ;Out port copies (used to match the behavior of official Script700)
    flushPort   resb    4                                                       ;Port values for flush
    portMod     resb    1                                                       ;In port was modified (bits 3-0) SPC700 is sleeping (7)
    tControl    resb    1                                                       ;Copy of $F1
                resb    2

    t0Step      resb    1                                                       ;Timer pulses left until next counter increase,
    t1Step      resb    1                                                       ; aka up counters (even though I use them to count down)
    t2Step      resb    2

    clkTotal    resd    1                                                       ;Total number of clock cycles left to execute
    clkExec     resd    1                                                       ;Number of cycles needed for 64kHz timer to increase
    clkLeft     resd    1                                                       ;Number of cycles left to execute until timer increase
    t8kHz       resd    1                                                       ;Clock cycles left until 8kHz pulse
    t64kHz      resd    1                                                       ;Clock cycles left until 64kHz pulse
    t64Cnt      resd    1                                                       ;64kHz counter (increased every 64kHz pulse)
    pSPCReg     resPTR  1                                                       ;Pointer to SPC700 Register Buffer

    pOpFetch    resPTR  1                                                       ;Pointer to opcode fetcher
    pDebug      resPTR  1                                                       ;Pointer to tracing routine
    dbgOpt      resd    1                                                       ;Debugging options

    PSW         resd    8                                                       ;Flags in dword form (see the SPCFlags STRUC)
    regPC       resPTR  1                                                       ;Storage for registers between calls (see the note by
                                                                                ; SPCFetch's caller/PC handling: this stores the full
                                                                                ; ESI/OP1 value, i.e. RAM base with PC in the low word)
    regYA       resd    1
    regSP       resPTR  1                                                       ;Likewise: RAM base with SP in the low byte (see PopB)
    regX        resd    1

%ifdef SHVC
    cbWrPort    resPTR  1                                                       ;Callback function to write port
    cbRdPort    resPTR  1                                                       ;Callback function to read port
    cbReset     resPTR  1                                                       ;Callback function to reset
%endif

%if SPEED
    oldT64      resd    1                                                       ;Value of 't64Cnt' at the last counter read
%endif

    t64DSP      resd    1                                                       ;Last cycles of DSP emulation

    spcVarEP    resd    1                                                       ;Endpoint of SPC700.asm variable

    ;Host stack pointer right after RunScript700's PushAD.  .700ERROR restores it, which drops any
    ; return address a subroutine leaves when it jumps there.  It sits past spcVarEP, so the context
    ; functions do not save it.
    scr700hsp   resPTR  1

    ;The part of the current 64 kHz tick that had passed when RunScript700 started, in 2.048 MHz
    ; units, or 0 when it started on a tick.  The waits of 'wi', 'wo' and 'f' start from minus it,
    ; as each tick adds a whole 32.  It sits past spcVarEP too, as it is used only during one call.
    scr700ofs   resd    1


;===================================================================================================
;Code

%ifndef WIN32
SECTION .text ALIGN=256
%else
SECTION .text ALIGN=16
%endif


;===================================================================================================
;Convert flags
;   Convert flags between internal 32-byte and external 8-bit format
;
;Expand PSW into 8 dwords (destroys bit flags)
%macro ExpPSW 0
    LoadPtr PBX,PSW+1
    Mov     DH,8
    %%Next:
        ShR     PS,1
        SetC    [PBX]
        LEA     PBX,[PBX+4]

    Dec     DH
    JNZ     %%Next
%endmacro

;Compress 8 dwords into PSW (byte flags are unaffected)
%macro CmpPSW 0
    LoadPtr PBX,PSW+1
    Mov     EDX,80h
    %%Next:
        Mov     DH,[PBX]
        LEA     PBX,[PBX+4]

    ShR     EDX,1
    JNC     %%Next
%endmacro



;===================================================================================================
;Initialize SPC700

PROC InitSPC

    Mov     PAX,[pAPURAM]
    Mov     [regPC],PAX
    Mov     AX,1FFh
    Mov     [regSP],PAX

    Mov     AX,0F0h
    Mov     byte [PAX+1],80h                                                    ;IPL ROM reading enabled
    Mov     dword [0Ch+PAX],0F0F0F00h                                           ;Counters set to 0Fh
    LblSt   pSPCReg,PSW

    LoadPtr PAX,scr700stk
    Add     PAX,255
    XOr     AL,AL
    Mov     [scr700stp],PAX

%ifdef SHVC
    Mov     PAX,[pAPURAM]                                                       ;Reset event callback function
    Add     PAX,EXT_WRPORT
    Mov     [cbWrPort],PAX

    Mov     PAX,[pAPURAM]                                                       ;Reset event callback function
    Add     PAX,EXT_RDPORT
    Mov     [cbRdPort],PAX

    Mov     PAX,[pAPURAM]                                                       ;Reset event callback function
    Add     PAX,EXT_RESET
    Mov     [cbReset],PAX
%endif

    Call    SetSPCDbgI,0,0                                                      ;Set fetch pointer to default if debugging is enabled

ENDP


;===================================================================================================
;Reset SPC700

PROC ResetSPC
USES ECX,EDX,ESI,EDI

    ;Erase 64K SPC RAM -----------------------
    Mov     PDI,[pAPURAM]
    Mov     EAX,-1                                                              ;Fill RAM with STOPs
    Mov     ECX,4000h
    Rep     StoSD

    ;Reset Function Registers ----------------
    Mov     PAX,[pAPURAM]
    Mov     AX,0F0h
    Mov     byte [PAX+0],0Ah                                                    ;Test gets set to 0Ah
    Mov     byte [PAX+1],80h                                                    ;Enable ROM reading, timers stopped as on reset
    Mov     dword [PAX+4],0                                                     ;Reset in-ports
    Mov     word [PAX+8],-1                                                     ;See above comment on erasing RAM
    Mov     dword [PAX+0Ah],0                                                   ;Timers set to 00h
    Mov     word [PAX+0Eh],0                                                    ;Counters set to 00h

    ;Copy IPL ROM into extra RAM -------------
%if IPLW
    LoadPtr PSI,iplROM                                                          ;Copy to RAM
    Mov     PDI,[pAPURAM]
    Mov     DI,ipl
    Mov     ECX,10h
    Rep     MovSD

    LoadPtr PSI,iplROM                                                          ;If IPL region writing is enabled, fill extra RAM
    LoadPtr PDI,extraRAM                                                        ; with IPL ROM
    Mov     ECX,10h
    Rep     MovSD
%endif

    ;Reset internal variables ----------------
    XOr     ECX,ECX
    Mov     dword [t8kHz],T8_CYC-1                                              ;Reset timer clocks
    Mov     dword [t64kHz],T64_CYC-1
    Mov     [t64Cnt],ECX
    Mov     [portMod],CL
    Mov     dword [t64DSP],-1

    ;Reset Script700 works -------------------
    Mov     [scr700stp],CL
    Mov     PCX,[scr700stp]
    XOr     EAX,EAX
    Dec     EAX
    Mov     [PCX],EAX

    LoadPtr PDI,scr700wrk
    Inc     EAX                                                                 ;Fill 0
    Mov     ECX,13                                                              ;scr700wrk(8) + scr700cmp(2) + scr700cnt(1)
    Rep     StoSD                                                               ; + scr700ptr(1) + scr700stf/scr700int(1)
    Mov     dword [scr700cnt],32
    Mov     byte [scr700stf],03h                                                ;Enable stacking address, and flashing ports

    Call    FixSPC,0FFC0h,0,0,0,0,0

%ifdef SHVC
    Mov     PAX,[pAPURAM]                                                       ;Reset event callback function
    Add     PAX,EXT_RESET
    Mov     [cbReset],PAX
%endif

ENDP


;===================================================================================================
;Debug SPC700

;Called internally by InitSPC/EmuAPUI (see x64.inc's EXPROC for why a DEF-exported name also called
; internally needs this split).

EXPROC SetSPCDbg, pSPCTrace, opts

    Mov     PAX,[pSPCTrace]
    Call    SetSPCDbgI,PAX,[opts]

ENDP

PROC SetSPCDbgI, pSPCTraceI, optsI
USES ECX,EDX

    Mov     PDX,[pDebug]                                                        ;PDX = Previous vector, returned below
    Mov     PCX,PDX
    Mov     PAX,[pSPCTraceI]
    Cmp     PAX,-1
    CMovX   NE,PCX,PAX                                                          ;If PAX = -1, leave pDebug unchanged
    Mov     [pDebug],PCX                                                        ;PCX = Vector now installed

    LblSt   pOpFetch,SPCFetch                                                   ;Disable instruction tracing
    Mov     EAX,[optsI]
    Cmp     EAX,-1                                                              ;Leave options as they are?
    JNE     .NewOpts
        Mov     EAX,[dbgOpt]                                                    ;   Yes, but recheck tracing with the vector now installed

    .NewOpts:
    Test    AL,SPC_TRACE                                                        ;If trace is enabled, set fetch pointer to watch
    JZ      .TraceOff
    Test    PCX,PCX                                                             ;Make sure the installed vector is not null
    JZ      .TraceOff
        LblSt   pOpFetch,SPCTrace

    .TraceOff:
    Cmp     dword [optsI],-1
    JE      .NoOpts

%ifdef DSP_INC
    Mov     AL,[optsI]                                                          ;Update disable envelope flags
    And     AL,DSP_PAUSE
    Mov     AH,[envFlag]
    And     AH,~DSP_PAUSE
    Or      AH,AL
    Mov     [envFlag],AH
%endif

    Mov     EAX,[optsI]                                                         ;Save options
    Mov     [dbgOpt],EAX

    .NoOpts:
    Mov     PAX,PDX                                                             ;Return the previous vector

ENDP


;===================================================================================================
;Fix SPC700 After Load

PROC FixSPC, inPC, inA, inY, inX, inPSW, inSP
USES ECX,EDX,EBX,ESI,EDI

    ;Load registers --------------------------
    XOr     EAX,EAX
    Mov     [outPort],EAX                                                       ;Initialize outPort

    Mov     AX,[inPC]
    Mov     [regPC],AX
    Mov     AL,[inA]
    Mov     AH,[inY]
    Mov     [regYA],EAX
    Mov     AL,[inX]
    Mov     [regX],AL
    Mov     AL,[inSP]
    Mov     [regSP],AL

    Mov     DL,[inPSW]
    LoadPtr PBX,PSW
    Mov     AH,8

    .Flag:
        Mov     dword [PBX],0
        ShR     DL,1
        SetC    [PBX+1]
        Add     PBX,4

    Dec     AH
    JNZ     .Flag

    Mov     RAM,[pAPURAM]                                                       ;Load location of SPC RAM
%ifndef WIN64
    Or      [PSW+P-1],RAM                                                       ;Into PSW.P (see the SPCFlags STRUC note --
%endif                                                                          ; x64 instead resolves this fresh from RAM/P
                                                                                ; every time via DPBase, no caching needed)
    Mov     AL,[RAM+t0]                                                         ;Initialize timer counters
    Dec     AL
    Mov     [t0Step],AL
    Mov     AL,[RAM+t1]
    Dec     AL
    Mov     [t1Step],AL
    Mov     AL,[RAM+t2]
    Dec     AL
    Mov     [t2Step],AL
    Mov     byte [t0Step+3],0

    Mov     EAX,[RAM+port0]                                                     ;Copy port values to inPortCp, outPortCp, flushPort
    Mov     [inPortCp],EAX
    Mov     [outPortCp],EAX
    Mov     [flushPort],EAX

    Mov     AL,[RAM+control]                                                    ;Copy control register for comparisons
    And     AL,87h
    Mov     [tControl],AL
    Mov     [RAM+control],AL

    ;Copy the correct extra RAM --------------
    LEA     PSI,[RAM+ipl]                                                       ;Setup registers to move data from Extra RAM to
    LoadPtr PDI,extraRAM                                                        ; IPL region
    Mov     ECX,10h

%if IPLW
    Test    AL,AL
    JNS     .NoRA
        Mov     PDI,PSI                                                         ;Setup registers to move ROM program into IPL region
        LoadPtr PSI,iplROM
    .NoRA:
%endif

    Rep     MovSD

ENDP


;===================================================================================================
;Get CPU Registers

EXPROC GetSPCRegs, pPC, pA, pY, pX, pPSW, pSP
USES EBX

    LoadPtr PBX,PSW+1
    Mov     AL,80h

    .Flag:
        Mov     AH,[PBX]
        Add     PBX,4

    ShR     AX,1
    JNC     .Flag

    Mov     PBX,[pPSW]
    Mov     [PBX],AL

    Mov     PBX,[pPC]
    Mov     AX,[regPC]
    Mov     [PBX],AX

    Mov     PBX,[pA]
    Mov     AX,[regYA]
    Mov     [PBX],AL

    Mov     PBX,[pY]
    Mov     [PBX],AH

    Mov     PBX,[pX]
    Mov     AL,[regX]
    Mov     [PBX],AL

    Mov     PBX,[pSP]
    Mov     AL,[regSP]
    Mov     [PBX],AL

ENDP


;===================================================================================================
;Write to APU RAM

EXPROC SetAPURAM, addr, val
USES EBX

    ;Write value to memory -------------------
    Mov     PBX,[pAPURAM]
    Mov     BX,[addr]
    Mov     AL,[val]
    Mov     [PBX],AL

    ;Check write -----------------------------
    Cmp     BX,ipl
    JAE     .WROM

    Dec     BH
    Cmp     BX,0FFF0h
    JB      .Done

    ;Handle function register ----------------
    Push    PCX,PDI,PBP
    Mov     PDI,[pAPURAM]
    LoadPtr PBP,.Return

    And     BL,0Fh
    MovZX   EBX,BL
    IdxLd   Mov,PBX,fncOfs,PBX*PTRSIZE
    Jmp     PBX

    .Return:
    Pop     PBP,PDI,PCX
    RetN

    ;Handle IPL ROM --------------------------
    .WROM:
    XOr     BX,BX

%if IPLW
    Test    byte [tControl],80h
    RetZ
%endif

    Push    PCX
    MovZX   ECX,word [addr]
    Sub     ECX,ipl

%if IPLW
    Mov     AL,[PBX+PCX+ipl]
    IdxSt   Mov,extraRAM,PCX,AL
    IdxLd   Mov,AL,iplROM,PCX
%else
    IdxLd   Mov,AL,extraRAM,PCX
%endif

    Mov     [PBX+PCX+ipl],AL
    Pop     PCX

    .Done:

ENDP


;===================================================================================================
;Read SPC700 Port Value Through the Registered Callback
;
;In:
;   PDX = Default port value (used as-is if no callback overrides it)
;   ESI = Port number
;
;Out:
;   PDX = Port value, possibly overridden by the registered callback
;
;Destroys:
;   EDX

%ifdef SHVC
PROC ReadPort

    Push    PAX

    Mov     PAX,[cbRdPort]
    Mov     PAX,[PAX]
    Test    PAX,PAX
    JZ      .NoCallback
        Push    PCX                                                             ;STDCALL is destroy PAX,PCX,PDX
        ExCall  PAX,PSI
        Pop     PCX
        Test    EAX,EAX
        JS      .NoCallback
        MovZX   EDX,AL

    .NoCallback:
    Pop     PAX

ENDP

;===================================================================================================
;Write SPC700 Port Value Through the Registered Callback
;
;In:
;   ESI = Port number
;   EDX = Write value

PROC WritePort

    Push    PAX

    Mov     PAX,[cbWrPort]
    Mov     PAX,[PAX]
    Test    PAX,PAX
    JZ      .NoCallback
        Push    PCX,PDX                                                         ;STDCALL is destroy PAX,PCX,PDX
        ExCall  PAX,PSI,EDX
        Pop     PDX,PCX

    .NoCallback:
    Pop     PAX

ENDP
%endif


;===================================================================================================
;Write from SPC700 Port

EXPROC InPort, portb, valb
USES ECX

    ;Set flag in portMod ---------------------
    MovZX   ECX,byte [portb]
    And     ECX,3
    Mov     AL,1
    ShL     AL,CL
    Or      [portMod],AL

    ;Write value to port ---------------------
    Mov     AL,[valb]
    IdxSt   Mov,inPortCp,PCX,AL
    IdxSt   Mov,flushPort,PCX,AL
    Add     PCX,[pAPURAM]
    Mov     [PCX+0F4h],AL

%ifdef SHVC
    Push    PDX,PSI
    Mov     ESI,ECX
    Sub     ESI,[pAPURAM]                                                       ;ESI = Port number again (SHVC is x86 only)
    MovZX   EDX,AL                                                              ;EDX = The byte written, without the rest of EAX
    Call    WritePort
    Pop     PSI,PDX
%endif

ENDP


;===================================================================================================
;Run Script700 emulation
;
;The subroutines below list their [in], [out] and [kept] registers.  Any other register except EBX
;and EBP may change in them.
;
;   EAX = Free
;       AL = Operator of the 'n' commands
;       AH = Opcode or operand type
;   EBX = Program cursor, an index into the Script700 area (-1 once the script has stopped)
;   ECX = Free
;       CL = Compare value that '?' reads (00h or 04h)
;       CH = See .700P1 and .700P2
;   EDX = Operand value
;   ESI = Operand from the program, then the port, work register, address or label it names
;   EDI = Size of the operand in the program
;   EBP = Base of the Script700 area (pSCRRAM)
;   ESP is kept in scr700hsp, so .700ERROR can drop the return addresses of any call depth.

PROC RunScript700, interrupt

    ;---------- Initialize ----------

    PushAD
    Mov     [scr700hsp],PSP                                                     ;Stack pointer for .700ERROR, at any call depth
    Mov     EBX,[scr700ptr]                                                     ;Resume where the script stopped
    Cmp     EBX,-1                                                              ;Stopped by an error?
    JE      .700EXIT                                                            ;   Yes, do not run it again

    ;NOTE: Since the argument cannot be obtained when EBP is changed, the argument is judged before
    ; assignment of EBP.
    Mov     dword [scr700ofs],0                                                 ;Started on a 64 kHz tick, unless set below
    Test    byte [interrupt],-1                                                 ;Called right after an awaited port event?
    Mov     PBP,[pSCRRAM]                                                       ;The program base
    JZ      .700RETURN                                                          ;   No

    Mov     EAX,[clkExec]                                                       ;SPC700 cycles past the last 64 kHz tick
    Sub     EAX,[clkLeft]
    Add     EAX,T64_CYC
    Sub     EAX,[t64kHz]
    XOr     EDX,EDX
    Mov     ECX,12                                                              ;In 2.048 MHz units, as the waits count (see APU.inc)
    Div     ECX
    Mov     [scr700ofs],EAX                                                     ;Where in the tick this run starts
    Add     [scr700cmp],EAX                                                     ;Add them to the time waited

    ;---------- Command Fetcher ----------
    ;Each command is entered with EBX past its opcode and leaves with EBX past its operands,
    ; going on at .700RETURN or stopping at .700END or .700EXIT to resume there later.

    .700RETURN:
    Test    byte [scr700stf],-1                                                 ;Aborted by the frontend (bit 7)?
    JS      .700ERROR                                                           ;   Yes
    Cmp     EBX,SCR700SIZE                                                      ;Past the Script700 area?
    JAE     .700ERROR                                                           ;   Yes

    Mov     AH,[PBP+PBX]                                                        ;Opcode
    Test    AH,AH                                                               ;'q' (00h), the end of the program?
    JZ      .700EXIT                                                            ;   Yes
    Inc     EBX
    Dec     AH                                                                  ;'w' (01h)?
    JZ      .700W                                                               ;   Yes
    Dec     AH                                                                  ;'m' (02h)?
    JZ      .700M                                                               ;   Yes
    Dec     AH                                                                  ;'c' (03h)?
    JZ      .700C                                                               ;   Yes
    Dec     AH                                                                  ;'n' (04h), also 'a', 's', 'u' and 'd'?
    JZ      .700N                                                               ;   Yes
    Dec     AH                                                                  ;'bra' (05h)?
    JZ      .700BRA                                                             ;   Yes
    Dec     AH                                                                  ;'beq' (06h)?
    JZ      .700BEQ                                                             ;   Yes
    Dec     AH                                                                  ;'bne' (07h)?
    JZ      .700BNE                                                             ;   Yes
    Dec     AH                                                                  ;'bge' (08h)?
    JZ      .700BGE                                                             ;   Yes
    Dec     AH                                                                  ;'ble' (09h)?
    JZ      .700BLE                                                             ;   Yes
    Dec     AH                                                                  ;'bgt' (0Ah)?
    JZ      .700BGT                                                             ;   Yes
    Dec     AH                                                                  ;'blt' (0Bh)?
    JZ      .700BLT                                                             ;   Yes
    Dec     AH                                                                  ;'bcc' (0Ch)?
    JZ      .700BCC                                                             ;   Yes
    Dec     AH                                                                  ;'blo' (0Dh)?
    JZ      .700BLO                                                             ;   Yes
    Dec     AH                                                                  ;'bhi' (0Eh)?
    JZ      .700BHI                                                             ;   Yes
    Dec     AH                                                                  ;'bcs' (0Fh)?
    JZ      .700BCS                                                             ;   Yes
    Dec     AH                                                                  ;'r' (10h)?
    JZ      .700R                                                               ;   Yes
    Dec     AH                                                                  ;'r0' (11h)?
    JZ      .700R0                                                              ;   Yes
    Dec     AH                                                                  ;'r1' (12h)?
    JZ      .700R1                                                              ;   Yes
    Dec     AH                                                                  ;'f' (13h)?
    JZ      .700F                                                               ;   Yes
    Dec     AH                                                                  ;'f0' (14h)?
    JZ      .700F0                                                              ;   Yes
    Dec     AH                                                                  ;'f1' (15h)?
    JZ      .700F1                                                              ;   Yes
    Dec     AH                                                                  ;'wi' (16h)?
    JZ      .700WI                                                              ;   Yes
    Dec     AH                                                                  ;'wo' (17h)?
    JZ      .700WO                                                              ;   Yes
    Dec     AH                                                                  ;'bp' (18h)?
    JZ      .700BP                                                              ;   Yes
    Jmp     .700ERROR                                                           ;   No, an unknown opcode

    ;---------- Parameter Value and Size ----------
    ;   AL  = [kept] Calculation operator of .700P2
    ;   AH  = [in] Parameter type, [out] without the '?' bit (10h)
    ;   CL  = [in] Address of compare parameter (Cmp1=00h, Cmp2=04h)
    ;   CH  = [kept] Error flag of .700P1 or setter mode of .700P2
    ;   EDX = [kept] Parameter value of .700P2
    ;   ESI = [out] Parameter value as stored in the program, or the compare value for '?'
    ;   EDI = [out] Binary size of parameter

    .700GETPVAL:
    MovZX   EDI,AH
    And     EDI,1Fh                                                             ;Keep a type byte read from data inside the table
    IdxLd   Mov,EDI,scrAsmSkip,PDI*4                                            ;Size of the operand value, by its type
    Test    AH,10h                                                              ;'?', the compare value?
    JNZ     .700GETPCMP                                                         ;   Yes
    Mov     ESI,[PBP+PBX]                                                       ;The operand value, masked to its size by each handler
    Ret

    .700GETPCMP:
    MovZX   ESI,CL
    IdxLd   Mov,ESI,scr700cmp,PSI                                               ;The compare value that CL selects
    And     AH,0Fh                                                              ;The type without the '?' bit
    Ret

    ;---------- No.1 Parameter Fetcher (Getter) ----------
    ;   AL  = [kept] Calculation operator of the 'n' commands, used by .700P2 next
    ;   AH  = [in] Parameter type
    ;   CL  = [in] Address of compare parameter (Cmp1=00h, Cmp2=04h)
    ;   CH  = [in] 00h, [out] 0FFh if the operand is out of range, so the caller ignores the command
    ;   EDX = [out] Parameter value (not set when CH = 0FFh)
    ;   EDI = [out] Binary size of parameter

    .700P1:
    Call    .700GETPVAL                                                         ;Operand value and its size
    Test    AH,AH                                                               ;'#', an immediate (00h)?
    JZ      .700P1N                                                             ;   Yes
    Dec     AH                                                                  ;A bare port (01h)?
    JZ      .700P1P                                                             ;   Yes
    Dec     AH                                                                  ;'i', an input port (02h)?
    JZ      .700P1I                                                             ;   Yes
    Dec     AH                                                                  ;'o', an output port (03h)?
    JZ      .700P1O                                                             ;   Yes
    Dec     AH                                                                  ;'w', a work register (04h)?
    JZ      .700P1W                                                             ;   Yes
    Dec     AH                                                                  ;'x', extra RAM (05h)?
    JZ      .700P1X                                                             ;   Yes
    Dec     AH                                                                  ;'r' or 'rb' (06h)?
    JZ      .700P1RB                                                            ;   Yes
    Dec     AH                                                                  ;'rw' (07h)?
    JZ      .700P1RW                                                            ;   Yes
    Dec     AH                                                                  ;'rd' (08h)?
    JZ      .700P1RD                                                            ;   Yes
    Dec     AH                                                                  ;'d' or 'db' (09h)?
    JZ      .700P1DB                                                            ;   Yes
    Dec     AH                                                                  ;'dw' (0Ah)?
    JZ      .700P1DW                                                            ;   Yes
    Dec     AH                                                                  ;'dd' (0Bh)?
    JZ      .700P1DD                                                            ;   Yes
    Dec     AH                                                                  ;'l', a label (0Ch)?
    JZ      .700P1L                                                             ;   Yes
    Jmp     .700ERROR                                                           ;   No, an unknown type

    .700P1N:                                                                                                        ; #[NUM]
    Mov     EDX,ESI
    Ret

    .700P1I:                                                                                                        ; i[PORT]
    And     ESI,3                                                               ;Ports 0 to 3
    IdxLdX  MovZX,PDX,byte,inPortCp,PSI                                         ;The input port
    Ret

    .700P1P:                                                                                                        ; [PORT]
    And     ESI,3                                                               ;Ports 0 to 3
    IdxLdX  MovZX,PDX,byte,outPortCp,PSI                                        ;The output port copy, as official Script700 reads it
%ifdef SHVC
    Call    ReadPort
%endif
    Ret

    .700P1O:                                                                                                        ; o[PORT]
    And     ESI,3                                                               ;Ports 0 to 3
    IdxLdX  MovZX,PDX,byte,outPort,PSI                                          ;The output port
%ifdef SHVC
    Call    ReadPort
%endif
    Ret

    .700P1W:                                                                                                        ; w[WORK]
    And     ESI,7                                                               ;w0 to w7
    IdxLd   Mov,EDX,scr700wrk,PSI*4
    Ret

    .700P1X:                                                                                                        ; x[XRAM]
    And     ESI,63                                                              ;64 bytes of extra RAM
    IdxLdX  MovZX,PDX,byte,extraRAM,PSI
    Ret

    .700P1RB:                                                                                                       ; r[RAM], rb[RAM]
    MovZX   ESI,SI                                                              ;16-bit RAM address
    Add     PSI,[pAPURAM]
    MovZX   EDX,byte [PSI]
    Ret

    .700P1RW:                                                                                                       ; rw[RAM]
    MovZX   ESI,SI                                                              ;16-bit RAM address
    Add     PSI,[pAPURAM]
    MovZX   EDX,word [PSI]
    Ret

    .700P1RD:                                                                                                       ; rd[RAM]
    MovZX   ESI,SI                                                              ;16-bit RAM address
    Add     PSI,[pAPURAM]
    Mov     EDX,[PSI]
    Ret

    .700P1DB:                                                                                                       ; d[DATA], db[DATA]
    And     ESI,7FFFFFFFh                                                       ;Bit 31 only marks a data label
    Add     ESI,[scr700dat]                                                     ;Offset in the Script700 area
    Cmp     ESI,SCR700SIZE-1                                                    ;Past its end, reading 1 byte?
    JA      .700P1DOUT                                                          ;   Yes, ignore the command
    MovZX   EDX,byte [PBP+PSI]
    Ret

    .700P1DW:                                                                                                       ; dw[DATA]
    And     ESI,7FFFFFFFh                                                       ;Bit 31 only marks a data label
    Add     ESI,[scr700dat]                                                     ;Offset in the Script700 area
    Cmp     ESI,SCR700SIZE-2                                                    ;Past its end, reading 2 bytes?
    JA      .700P1DOUT                                                          ;   Yes, ignore the command
    MovZX   EDX,word [PBP+PSI]
    Ret

    .700P1DD:                                                                                                       ; dd[DATA]
    And     ESI,7FFFFFFFh                                                       ;Bit 31 only marks a data label
    Add     ESI,[scr700dat]                                                     ;Offset in the Script700 area
    Cmp     ESI,SCR700SIZE-4                                                    ;Past its end, reading 4 bytes?
    JA      .700P1DOUT                                                          ;   Yes, ignore the command
    Mov     EDX,[PBP+PSI]
    Ret

    .700P1DOUT:
    Mov     CH,-1                                                               ;0FFh tells the caller to ignore this command (callers clear
    Ret                                                                         ; CH before calling, and no getter changes it)

    .700P1L:                                                                                                        ; l[LABEL]
    And     ESI,1023                                                            ;Labels wrap at 1024
    IdxLd   Mov,EDX,scr700lbl,PSI*4
    Ret

    ;---------- No.2 Parameter Fetcher (Setter) ----------
    ;   AL  = [in] Calculation operator ('n' commands only)
    ;   AH  = [in] Parameter type
    ;   CL  = [in] Address of compare parameter (Cmp1=00h, Cmp2=04h)
    ;   CH  = [in] Setter mode (Move=00h, Calc=01h)
    ;   EDX = [in] Parameter value
    ;   EDI = [out] Binary size of parameter

    .700P2:
    Call    .700GETPVAL                                                         ;Operand value and its size
    Test    AH,AH                                                               ;'#', an immediate (00h)?
    JZ      .700P2N                                                             ;   Yes
    Dec     AH                                                                  ;A bare port (01h)?
    JZ      .700P2P                                                             ;   Yes
    Dec     AH                                                                  ;'i', an input port (02h)?
    JZ      .700P2I                                                             ;   Yes
    Dec     AH                                                                  ;'o', an output port (03h)?
    JZ      .700P2O                                                             ;   Yes
    Dec     AH                                                                  ;'w', a work register (04h)?
    JZ      .700P2W                                                             ;   Yes
    Dec     AH                                                                  ;'x', extra RAM (05h)?
    JZ      .700P2X                                                             ;   Yes
    Dec     AH                                                                  ;'r' or 'rb' (06h)?
    JZ      .700P2RB                                                            ;   Yes
    Dec     AH                                                                  ;'rw' (07h)?
    JZ      .700P2RW                                                            ;   Yes
    Dec     AH                                                                  ;'rd' (08h)?
    JZ      .700P2RD                                                            ;   Yes
    Dec     AH                                                                  ;'d' or 'db' (09h)?
    JZ      .700P2DB                                                            ;   Yes
    Dec     AH                                                                  ;'dw' (0Ah)?
    JZ      .700P2DW                                                            ;   Yes
    Dec     AH                                                                  ;'dd' (0Bh)?
    JZ      .700P2DD                                                            ;   Yes
    Dec     AH                                                                  ;'l', a label (0Ch)?
    JZ      .700P2L                                                             ;   Yes
    Jmp     .700ERROR                                                           ;   No, an unknown type

    .700P2N:                                                                                                        ; #[NUM] (NOP)
    Ret

    .700P2P:                                                                                                        ; [PORT]
    And     ESI,3                                                               ;Ports 0 to 3
    Test    CH,CH                                                               ;A plain move ('m')?
    JZ      .700P2I2                                                            ;   Yes
        IdxLdX  MovZX,PCX,byte,outPortCp,PSI                                    ;The output port copy, as for reading
        Call    .700NCAL                                                        ;Apply the operator, current value first
    Jmp     .700P2I2                                                            ;Written as an input port

    .700P2I:                                                                                                        ; i[PORT]
    And     ESI,3                                                               ;Ports 0 to 3
    Test    CH,CH                                                               ;A plain move ('m')?
    JZ      .700P2I2                                                            ;   Yes
        IdxLdX  MovZX,PCX,byte,inPortCp,PSI                                     ;The current value
        Call    .700NCAL

    .700P2I2:                                                                   ;EDX holds the new value
    IdxSt   Mov,flushPort,PSI,DL                                                ;Queued for the next 'f'
    Test    byte [scr700stf],02h                                                ;Write the port right away ('f1')?
    JZ      .700P2I3                                                            ;   No, only on 'f'

    Mov     ECX,ESI                                                             ;Mark the port as written by the 65816
    Mov     AL,1
    ShL     AL,CL
    Or      [portMod],AL
    IdxSt   Mov,inPortCp,PSI,DL                                                 ;The input port
    Add     PSI,[pAPURAM]
    Mov     [PSI+0F4h],DL                                                       ;And what the SPC700 reads at $F4-$F7
%ifdef SHVC
    Mov     ESI,ECX                                                             ;WritePort takes the port number, not the address above
    MovZX   EDX,DL                                                              ;And only the byte the port got
    Call    WritePort
%endif

    .700P2I3:
    Ret

    .700P2O:                                                                                                        ; o[PORT]
    And     ESI,3                                                               ;Ports 0 to 3
    Test    CH,CH                                                               ;A plain move ('m')?
    JZ      .700P2O2                                                            ;   Yes
        IdxLdX  MovZX,PCX,byte,outPort,PSI
        Call    .700NCAL

    .700P2O2:
    IdxSt   Mov,outPort,PSI,DL                                                  ;The output port
    IdxSt   Mov,outPortCp,PSI,DL                                                ;And its copy
    Ret

    .700P2W:                                                                                                        ; w[WORK]
    And     ESI,7                                                               ;w0 to w7
    Test    CH,CH                                                               ;A plain move ('m')?
    JZ      .700P2W2                                                            ;   Yes
        IdxLd   Mov,ECX,scr700wrk,PSI*4
        Call    .700NCAL

    .700P2W2:
    IdxSt   Mov,scr700wrk,PSI*4,EDX
    Ret

    .700P2X:                                                                                                        ; x[XRAM]
    And     ESI,63                                                              ;64 bytes of extra RAM
    Test    CH,CH                                                               ;A plain move ('m')?
    JZ      .700P2X2                                                            ;   Yes
        IdxLdX  MovZX,PCX,byte,extraRAM,PSI
        Call    .700NCAL

    .700P2X2:
    IdxSt   Mov,extraRAM,PSI,DL
    Ret

    .700P2RB:                                                                                                       ; r[RAM], rb[RAM]
    MovZX   ESI,SI                                                              ;16-bit RAM address
    Add     PSI,[pAPURAM]
    Test    CH,CH                                                               ;A plain move ('m')?
    JZ      .700P2RB2                                                           ;   Yes
        MovZX   ECX,byte [PSI]
        Call    .700NCAL

    .700P2RB2:
    Mov     [PSI],DL
    Ret

    .700P2RW:                                                                                                       ; rw[RAM]
    MovZX   ESI,SI                                                              ;16-bit RAM address
    Add     PSI,[pAPURAM]
    Test    CH,CH                                                               ;A plain move ('m')?
    JZ      .700P2RW2                                                           ;   Yes
        MovZX   ECX,word [PSI]
        Call    .700NCAL

    .700P2RW2:
    Mov     [PSI],DX
    Ret

    .700P2RD:                                                                                                       ; rd[RAM]
    MovZX   ESI,SI                                                              ;16-bit RAM address
    Add     PSI,[pAPURAM]
    Test    CH,CH                                                               ;A plain move ('m')?
    JZ      .700P2RD2                                                           ;   Yes
        Mov     ECX,[PSI]
        Call    .700NCAL

    .700P2RD2:
    Mov     [PSI],EDX
    Ret

    .700P2DB:                                                                                                       ; d[DATA], db[DATA]
    And     ESI,7FFFFFFFh                                                       ;Bit 31 only marks a data label
    Add     ESI,[scr700dat]                                                     ;Offset in the Script700 area
    Cmp     ESI,SCR700SIZE-1                                                    ;Past its end, writing 1 byte?
    JA      .700P2DOUT                                                          ;   Yes, ignore the write

    Add     PSI,PBP
    Test    CH,CH                                                               ;A plain move ('m')?
    JZ      .700P2DB2                                                           ;   Yes
        MovZX   ECX,byte [PSI]
        Call    .700NCAL

    .700P2DB2:
    Mov     [PSI],DL
    Ret

    .700P2DW:                                                                                                       ; dw[DATA]
    And     ESI,7FFFFFFFh                                                       ;Bit 31 only marks a data label
    Add     ESI,[scr700dat]                                                     ;Offset in the Script700 area
    Cmp     ESI,SCR700SIZE-2                                                    ;Past its end, writing 2 bytes?
    JA      .700P2DOUT                                                          ;   Yes, ignore the write

    Add     PSI,PBP
    Test    CH,CH                                                               ;A plain move ('m')?
    JZ      .700P2DW2                                                           ;   Yes
        MovZX   ECX,word [PSI]
        Call    .700NCAL

    .700P2DW2:
    Mov     [PSI],DX
    Ret

    .700P2DD:                                                                                                       ; dd[DATA]
    And     ESI,7FFFFFFFh                                                       ;Bit 31 only marks a data label
    Add     ESI,[scr700dat]                                                     ;Offset in the Script700 area
    Cmp     ESI,SCR700SIZE-4                                                    ;Past its end, writing 4 bytes?
    JA      .700P2DOUT                                                          ;   Yes, ignore the write

    Add     PSI,PBP
    Test    CH,CH                                                               ;A plain move ('m')?
    JZ      .700P2DD2                                                           ;   Yes
        Mov     ECX,[PSI]
        Call    .700NCAL

    .700P2DD2:
    Mov     [PSI],EDX
    Ret

    .700P2DOUT:
    Ret                                                                         ;Outside the data area, so the write is ignored

    .700P2L:                                                                                                        ; l[LABEL]
    And     ESI,1023                                                            ;Labels wrap at 1024
    Test    CH,CH                                                               ;A plain move ('m')?
    JZ      .700P2L2                                                            ;   Yes
        IdxLd   Mov,ECX,scr700lbl,PSI*4
        Call    .700NCAL

    .700P2L2:
    IdxLd   Mov,ECX,scr700lbl,PSI*4
    Test    ECX,ECX                                                             ;A label in the program (bit 31 clear)?
    JNS     .700P2LOUT                                                          ;   Yes, it cannot be changed, not even to -1
        Or      EDX,80000000h                                                   ;Bit 31 keeps branches from jumping to a value written here
        IdxSt   Mov,scr700lbl,PSI*4,EDX

    .700P2LOUT:
    Ret

    ;---------- Command Main Routine (CALC) ----------

    .700W:                                                                                                          ; w
    Mov     AH,[PBP+PBX]                                                        ;Operand type
    Inc     EBX
    XOr     CX,CX                                                               ;No error yet, and '?' is compare value 1
    Call    .700P1                                                              ;The wait
    Add     EBX,EDI
    Test    CH,CH                                                               ;Is the operand out of range?
    JNZ     .700RETURN                                                          ;   Yes, ignore this command
    Add     [scr700cnt],EDX                                                     ;Add the wait
    Cmp     dword [scr700cnt],32                                                ;Less than one 64 kHz tick?
    JL      .700RETURN                                                          ;   Yes, go on without waiting
    Jmp     .700END                                                             ;Wait, then resume at the next command

    .700M:                                                                                                          ; m
    Mov     AH,[PBP+PBX]                                                        ;Operand type
    Inc     EBX
    XOr     CX,CX                                                               ;No error yet, and '?' is compare value 1
    Call    .700P1                                                              ;The value to move
    Add     EBX,EDI
    Test    CH,CH                                                               ;Is the operand out of range?
    JNZ     .700SKIPP                                                           ;   Yes, ignore this command
    Mov     AH,[PBP+PBX]                                                        ;Operand type
    Inc     EBX
    Mov     CX,0004h                                                            ;A plain move, and '?' is compare value 2
    Call    .700P2                                                              ;Store it into the 2nd operand
    Add     EBX,EDI
    Jmp     .700RETURN

    .700C:                                                                                                          ; c
    Mov     AH,[PBP+PBX]                                                        ;Operand type
    Inc     EBX
    XOr     CX,CX                                                               ;No error yet, and '?' is compare value 1
    Call    .700P1                                                              ;Compare value 1
    Add     EBX,EDI
    Test    CH,CH                                                               ;Is the operand out of range?
    JNZ     .700SKIPP                                                           ;   Yes, ignore this command
    Push    PDX                                                                 ;Keep the 1st value until the 2nd is known to be valid
    Mov     AH,[PBP+PBX]                                                        ;Operand type
    Inc     EBX
    Mov     CX,0004h                                                            ;No error yet, and '?' is compare value 2
    Call    .700P1                                                              ;Compare value 2
    Add     EBX,EDI
    Test    CH,CH                                                               ;Is the operand out of range? ('Pop' keeps the flags)
    Pop     PCX
    JNZ     .700RETURN                                                          ;   Yes, ignore this command
    Mov     [scr700cmp],ECX
    Mov     [scr700cmp+4],EDX
    Jmp     .700RETURN

    .700N:                                                                                                          ; a, s, u, d, n
    Mov     AX,[PBP+PBX]                                                        ;Operator (AL) and operand type (AH)
    Add     EBX,2
    XOr     CX,CX                                                               ;No error yet, and '?' is compare value 1
    Call    .700P1                                                              ;The 1st operand
    Add     EBX,EDI
    Test    CH,CH                                                               ;Is the operand out of range?
    JNZ     .700SKIPP                                                           ;   Yes, ignore this command
    Mov     AH,[PBP+PBX]                                                        ;Operand type
    Inc     EBX
    Mov     CX,0104h                                                            ;Calculate, and '?' is compare value 2
    Call    .700P2                                                              ;Apply it to the 2nd operand
    Add     EBX,EDI
    Jmp     .700RETURN

    ;NOTE: Skips the next parameter, then fetches the next command.  Used to ignore a command whose
    ; earlier operand was out of range.
    .700SKIPP:
    Mov     AH,[PBP+PBX]                                                        ;Operand type
    Inc     EBX
    Call    .700GETPVAL                                                         ;Its size
    Add     EBX,EDI
    Jmp     .700RETURN

    ;---------- Calculator of the 'n' Commands ----------
    ;   AL  = [in] Calculation operator (00h-0Dh, any other value is an error)
    ;   ECX = [in] Current value
    ;   EDX = [in] Parameter value, [out] Result (the current value if the division fails)
    ;   ESI = [kept] Where .700P2 stores the result
    ;   EDI = [kept] Binary size of parameter, returned by .700P2

    .700NCAL:
    Test    AL,AL                                                               ;'+' (00h)?
    JZ      .700NCALADD                                                         ;   Yes
    Dec     AL                                                                  ;'-' (01h)?
    JZ      .700NCALSUB                                                         ;   Yes
    Dec     AL                                                                  ;'*' (02h)?
    JZ      .700NCALMUL                                                         ;   Yes
    Dec     AL                                                                  ;'/' (03h)?
    JZ      .700NCALIDIV                                                        ;   Yes
    Dec     AL                                                                  ;'\' (04h)?
    JZ      .700NCALDIV                                                         ;   Yes
    Dec     AL                                                                  ;'%' (05h)?
    JZ      .700NCALIMOD                                                        ;   Yes
    Dec     AL                                                                  ;'$' (06h)?
    JZ      .700NCALMOD                                                         ;   Yes
    Dec     AL                                                                  ;'&' (07h)?
    JZ      .700NCALAND                                                         ;   Yes
    Dec     AL                                                                  ;'|' (08h)?
    JZ      .700NCALOR                                                          ;   Yes
    Dec     AL                                                                  ;'^' (09h)?
    JZ      .700NCALXOR                                                         ;   Yes
    Dec     AL                                                                  ;'<' (0Ah)?
    JZ      .700NCALSHL                                                         ;   Yes
    Dec     AL                                                                  ;'>' (0Bh)?
    JZ      .700NCALSHR                                                         ;   Yes
    Dec     AL                                                                  ;'_' (0Ch)?
    JZ      .700NCALSAR                                                         ;   Yes
    Dec     AL                                                                  ;'!' (0Dh)?
    JZ      .700NCALNOT                                                         ;   Yes
    Jmp     .700ERROR                                                           ;   No, an unknown operator

    .700NCALADD:                                                                                                    ; + (ADD)
    Add     EDX,ECX
    Ret

    .700NCALSUB:                                                                                                    ; - (SUB)
    Sub     ECX,EDX                                                             ;Current value minus the operand
    Mov     EDX,ECX
    Ret

    .700NCALMUL:                                                                                                    ; * (MUL)
    IMul    EDX,ECX                                                             ;Low 32 bits of the product
    Ret

    .700NCALIDIV:                                                                                                   ; / (IDIV)
    Test    EDX,EDX                                                             ;Division by 0?
    JZ      .700NCALERROR                                                       ;   Yes, keep the value
    Cmp     EDX,-1                                                              ;Division by -1?
    JNE     .700NCALIDIV2                                                       ;   No
    Cmp     ECX,80000000h                                                       ;80000000h / -1, which overflows?
    JE      .700NCALERROR                                                       ;   Yes, keep the value

    .700NCALIDIV2:
    Mov     EAX,ECX                                                             ;Current value divided by the operand
    Mov     ECX,EDX
    CDQ
    IDiv    ECX
    Mov     EDX,EAX                                                             ;The quotient
    Ret

    .700NCALDIV:                                                                                                    ; \_(DIV)
    Test    EDX,EDX                                                             ;Division by 0?
    JZ      .700NCALERROR                                                       ;   Yes, keep the value
    Mov     EAX,ECX                                                             ;Current value divided by the operand, unsigned
    Mov     ECX,EDX
    XOr     EDX,EDX
    Div     ECX
    Mov     EDX,EAX                                                             ;The quotient
    Ret

    .700NCALIMOD:                                                                                                   ; % (IMOD)
    Test    EDX,EDX                                                             ;Division by 0?
    JZ      .700NCALERROR                                                       ;   Yes, keep the value
    Cmp     EDX,-1                                                              ;Division by -1?
    JNE     .700NCALIMOD2                                                       ;   No
    Cmp     ECX,80000000h                                                       ;80000000h % -1, which overflows?
    JE      .700NCALERROR                                                       ;   Yes, keep the value

    .700NCALIMOD2:
    Mov     EAX,ECX                                                             ;Current value divided by the operand
    Mov     ECX,EDX
    CDQ
    IDiv    ECX                                                                 ;The remainder is in EDX
    Ret

    .700NCALMOD:                                                                                                    ; $ (MOD)
    Test    EDX,EDX                                                             ;Division by 0?
    JZ      .700NCALERROR                                                       ;   Yes, keep the value
    Mov     EAX,ECX                                                             ;Current value divided by the operand, unsigned
    Mov     ECX,EDX
    XOr     EDX,EDX
    Div     ECX                                                                 ;The remainder is in EDX
    Ret

    .700NCALERROR:
    Mov     EDX,ECX                                                             ;The value stays as it is
    Ret

    .700NCALAND:                                                                                                    ; & (AND)
    And     EDX,ECX
    Ret

    .700NCALOR:                                                                                                     ; | (OR)
    Or      EDX,ECX
    Ret

    .700NCALXOR:                                                                                                    ; ^ (XOR)
    XOr     EDX,ECX
    Ret

    .700NCALSHL:                                                                                                    ; < (SHL)
    Mov     EAX,ECX
    Mov     CL,DL                                                               ;Shift count, taken modulo 32
    ShL     EAX,CL
    Mov     EDX,EAX
    Ret

    .700NCALSHR:                                                                                                    ; > (SHR)
    Mov     EAX,ECX
    Mov     CL,DL
    ShR     EAX,CL
    Mov     EDX,EAX
    Ret

    .700NCALSAR:                                                                                                    ; _ (SAR)
    Mov     EAX,ECX
    Mov     CL,DL
    SAR     EAX,CL                                                              ;Arithmetic shift, keeping the sign
    Mov     EDX,EAX
    Ret

    .700NCALNOT:                                                                                                    ; ! (NOT)
    Not     EDX                                                                 ;The operand inverted, the current value is not used
    Ret

    ;---------- Command Main Routine (JUMP) ----------

    .700BRA:                                                                                                        ; bra (TRUE)
    Mov     SI,[PBP+PBX]                                                        ;Label number, or 8000h + n to read it from wn
    Add     EBX,2
    Test    SI,SI                                                               ;From a work register?
    JNS     .700BRAN                                                            ;   No
    And     ESI,7
    IdxLd   Mov,ESI,scr700wrk,PSI*4                                             ;The label number in wn

    .700BRAN:
    And     ESI,1023                                                            ;Labels wrap at 1024
    IdxLd   Mov,ESI,scr700lbl,PSI*4                                             ;Where the label points
    Cmp     ESI,SCR700SIZE                                                      ;Undefined (-1), a data label (bit 31) or past the area?
    JAE     .700RETURN                                                          ;   Yes, do not branch

    Mov     EDX,EBX                                                             ;Return address
    Mov     EBX,ESI                                                             ;Branch
    Test    byte [scr700stf],01h                                                ;Push the return address ('r1')?
    JZ      .700RETURN                                                          ;   No

    Mov     PCX,[scr700stp]
    Sub     CL,4                                                                ;The stack wraps within its 256 bytes
    Mov     [scr700stp],PCX
    Mov     [PCX],EDX                                                           ;Push the return address
    Sub     CL,4
    Mov     dword [PCX],-1                                                      ;Mark the slot below as empty (-1)
    Jmp     .700RETURN

    .700BEQ:                                                                                                        ; beq (CmpParam2 == CmpParam1)
    Mov     ECX,[scr700cmp+4]
    Cmp     ECX,[scr700cmp]                                                     ;Equal?
    JE      .700BRA                                                             ;   Yes
    Add     EBX,2                                                               ;   No, past the label number
    Jmp     .700RETURN

    .700BNE:                                                                                                        ; bne (CmpParam2 != CmpParam1)
    Mov     ECX,[scr700cmp+4]
    Cmp     ECX,[scr700cmp]                                                     ;Not equal?
    JNE     .700BRA                                                             ;   Yes
    Add     EBX,2                                                               ;   No, past the label number
    Jmp     .700RETURN

    .700BGE:                                                                                                        ; bge ((signed)CmpParam2 >= CmpParam1)
    Mov     ECX,[scr700cmp+4]
    Cmp     ECX,[scr700cmp]                                                     ;2nd >= 1st, signed?
    JGE     .700BRA                                                             ;   Yes
    Add     EBX,2                                                               ;   No, past the label number
    Jmp     .700RETURN

    .700BLE:                                                                                                        ; ble ((signed)CmpParam2 <= CmpParam1)
    Mov     ECX,[scr700cmp+4]
    Cmp     ECX,[scr700cmp]                                                     ;2nd <= 1st, signed?
    JLE     .700BRA                                                             ;   Yes
    Add     EBX,2                                                               ;   No, past the label number
    Jmp     .700RETURN

    .700BGT:                                                                                                        ; bgt ((signed)CmpParam2 > CmpParam1)
    Mov     ECX,[scr700cmp+4]
    Cmp     ECX,[scr700cmp]                                                     ;2nd > 1st, signed?
    JG      .700BRA                                                             ;   Yes
    Add     EBX,2                                                               ;   No, past the label number
    Jmp     .700RETURN

    .700BLT:                                                                                                        ; blt ((signed)CmpParam2 < CmpParam1)
    Mov     ECX,[scr700cmp+4]
    Cmp     ECX,[scr700cmp]                                                     ;2nd < 1st, signed?
    JL      .700BRA                                                             ;   Yes
    Add     EBX,2                                                               ;   No, past the label number
    Jmp     .700RETURN

    .700BCC:                                                                                                        ; bcc ((unsigned)CmpParam2 >= CmpParam1)
    Mov     ECX,[scr700cmp+4]
    Cmp     ECX,[scr700cmp]                                                     ;2nd >= 1st, unsigned?
    JAE     .700BRA                                                             ;   Yes
    Add     EBX,2                                                               ;   No, past the label number
    Jmp     .700RETURN

    .700BLO:                                                                                                        ; blo ((unsigned)CmpParam2 <= CmpParam1)
    Mov     ECX,[scr700cmp+4]
    Cmp     ECX,[scr700cmp]                                                     ;2nd <= 1st, unsigned?
    JBE     .700BRA                                                             ;   Yes
    Add     EBX,2                                                               ;   No, past the label number
    Jmp     .700RETURN

    .700BHI:                                                                                                        ; bhi ((unsigned)CmpParam2 > CmpParam1)
    Mov     ECX,[scr700cmp+4]
    Cmp     ECX,[scr700cmp]                                                     ;2nd > 1st, unsigned?
    JA      .700BRA                                                             ;   Yes
    Add     EBX,2                                                               ;   No, past the label number
    Jmp     .700RETURN

    .700BCS:                                                                                                        ; bcs ((unsigned)CmpParam2 < CmpParam1)
    Mov     ECX,[scr700cmp+4]
    Cmp     ECX,[scr700cmp]                                                     ;2nd < 1st, unsigned?
    JB      .700BRA                                                             ;   Yes
    Add     EBX,2                                                               ;   No, past the label number
    Jmp     .700RETURN

    .700R:                                                                                                          ; r
    Mov     PCX,[scr700stp]
    Mov     EDX,[PCX]                                                           ;Return address on the top
    Cmp     EDX,-1                                                              ;Is the stack empty (-1)?
    JE      .700RETURN                                                          ;   Yes, go on
    Add     CL,4                                                                ;Pop it, within the 256 bytes
    Mov     [scr700stp],PCX
    Mov     EBX,EDX                                                             ;Return, and push again from now on

    .700R1:                                                                                                         ; r1
    Or      byte [scr700stf],01h                                                ;Push return addresses on branches
    Jmp     .700RETURN

    .700R0:                                                                                                         ; r0
    And     byte [scr700stf],~01h                                               ;Do not push return addresses
    Jmp     .700RETURN

    ;---------- Command Main Routine (I/O PORTS) ----------

    .700F:                                                                                                          ; f
    Or      byte [portMod],0Fh                                                  ;Mark all four ports as written by the 65816
    Mov     EDX,[flushPort]                                                     ;The last value written to each port
    Mov     [inPortCp],EDX                                                      ;The input ports
    Mov     PSI,[pAPURAM]
    Mov     [PSI+0F4h],EDX                                                      ;And what the SPC700 reads at $F4-$F7
%ifdef SHVC
    Mov     ESI,-1                                                              ;All four ports
    Call    WritePort
%endif
    Mov     DL,08h
    And     byte [scr700stf],40h                                                ;Clear all flags but transfer mode (bit 6)
    SetZ    CL
    ShR     DL,CL                                                               ;Bit 3 in SHVC-SOUND transfer mode, bit 2 otherwise
    Or      [scr700stf],DL                                                      ;Wait until port 0 matches the value written

    XOr     EDX,EDX
    Mov     [scr700cnt],EDX                                                     ;No timed wait
    Sub     EDX,[scr700ofs]
    Mov     [scr700cmp],EDX                                                     ;Start counting, less the part of this tick already gone
    Jmp     .700END                                                             ;Wait, then resume at the next command

    .700F1:                                                                                                         ; f1
    Or      byte [scr700stf],02h                                                ;Write ports right away
    Jmp     .700RETURN

    .700F0:                                                                                                         ; f0
    And     byte [scr700stf],~02h                                               ;Write ports only on 'f'
    Jmp     .700RETURN

    ;---------- Port Number of 'wi' and 'wo' ----------
    ;   EBX = [in] Points at the parameter, [out] past it
    ;   CH  = [out] 0FFh if the parameter is out of range, as from .700P1
    ;   DL  = [out] 80h + port number, the value scr700int waits for

    .700WX:
    Mov     AH,[PBP+PBX]                                                        ;Operand type
    Inc     EBX
    XOr     CX,CX                                                               ;No error yet, and '?' is compare value 1
    Call    .700P1                                                              ;The port number
    Add     EBX,EDI
    Test    CH,CH                                                               ;Is the operand out of range?
    JNZ     .700WXSKIP                                                          ;   Yes, the caller ignores this command
    And     DL,3                                                                ;Ports 0 to 3
    Or      DL,80h                                                              ;Bit 7 marks the wait as active
    XOr     ESI,ESI
    Sub     ESI,[scr700ofs]
    Mov     [scr700cmp],ESI                                                     ;Start counting, less the part of this tick already gone

    .700WXSKIP:
    Ret

    .700WI:                                                                                                         ; wi
    Call    .700WX
    Test    CH,CH                                                               ;Is the operand out of range?
    JNZ     .700RETURN                                                          ;   Yes, ignore this command
    Mov     [scr700int],DL                                                      ;Wait until the SPC700 reads the port
    Jmp     .700EXIT                                                            ;Stop until then

    .700WO:                                                                                                         ; wo
    Call    .700WX
    Test    CH,CH                                                               ;Is the operand out of range?
    JNZ     .700RETURN                                                          ;   Yes, ignore this command
    Mov     [scr700int+1],DL                                                    ;Wait until the SPC700 writes the port
    Jmp     .700EXIT                                                            ;Stop until then

    ;---------- Command Main Routine (REQUEST) ----------

    .700BP:
    Mov     AH,[PBP+PBX]                                                        ;Operand type
    Inc     EBX
    XOr     CX,CX                                                               ;No error yet, and '?' is compare value 1
    Call    .700P1                                                              ;The value passed to the frontend
    Add     EBX,EDI
    Test    CH,CH                                                               ;Is the operand out of range?
    JNZ     .700RETURN                                                          ;   Yes, ignore this command

    Test    dword [apuCbMask],CBE_REQBP                                         ;Does the frontend take breakpoint requests?
    JZ      .700RETURN                                                          ;   No, ignore 'bp'
    Mov     PCX,[apuCbFunc]
    Test    PCX,PCX                                                             ;Is a callback installed?
    JZ      .700RETURN                                                          ;   No, ignore 'bp'

    MovZX   EDX,DX                                                              ;Only the low 16 bits are passed
    ExCall  PCX,CBE_REQBP,EDX,FCH_PAUSE,0
    Jmp     .700RETURN

    ;---------- Error ----------

    .700ERROR:
    Mov     PSP,[scr700hsp]                                                     ;Drop any return addresses a failing subroutine left
    Mov     EBX,-1                                                              ;Program pointer -1, as the script has stopped

    ;---------- Exit ----------

    .700EXIT:
    Mov     dword [scr700cnt],0                                                 ;No timed wait, only a port wait resumes the script

    ;---------- Finalize ----------

    .700END:
    Mov     [scr700ptr],EBX                                                     ;Where to resume
    PopAD

ENDP


;===================================================================================================
;Emulate SPC700

PROC EmuSPC, cyc

    Test    byte [dbgOpt],SPC_HALT
    JZ      .NoHalt
        XOr     EAX,EAX
        RetN

    .NoHalt:
    PushAD                                                                      ;Save all registers and load EAX with the number of
    Mov     EAX,[cyc]                                                           ; clock cycles to execute

%if DEBUG                                                                       ;EBP = Location to jump to after handling an opcode
    Mov     PBP,[pOpFetch]
%else
    LoadPtr PBP,SPCFetch
%endif

    ;Setup clock cycle execution -------------
    ;clkLeft contains the number of clock cycles to emulate until timer 2 increases or it is time to quit
    Mov     [clkTotal],EAX
    Sub     EAX,[t64kHz]                                                        ;If clkTotal > t64kHz, clkExec = t64kHz
    CDQ                                                                         ; else clkExec = clkTotal (EAX)
    And     EAX,EDX
    Add     EAX,[t64kHz]

    Mov     [clkExec],EAX                                                       ;Save cycles to want to execute this lap
    Mov     [clkLeft],EAX

    ;Load x86 registers ----------------------
    Mov     PDI,[pAPURAM]
    Mov     PSI,[regPC]
    Mov     EAX,[regYA]
    Mov     CH,[regX]

    ;Update DSP data register ----------------
    ;(Incase it was modifed during DSP emulation)
    MovZX   EBX,byte [RAM+dspAddr]
    And     EBX,7Fh                                                             ;Registers $80-$FF mirror $00-$7F, as in Func2
    IdxLd   Mov,CL,dsp,PBX
    Mov     [RAM+dspData],CL

%if DEBUG
    Jmp     PBP                                                                 ;Jump into emulation routine
%else
    Jmp     SPCFetch
%endif

SPCExit:
    Mov     [regPC],PSI                                                         ;Save emulated registers
    Mov     [regYA],EAX
    Mov     [regX],CH
    PopAD                                                                       ;Restore registers before call
    Mov     EAX,[clkTotal]                                                      ;Return clock cycles left to emulate

ENDP


;===================================================================================================
;Opcode Fetcher
;
;Fetches the next opcode and jumps to the appropriate handler.  Keeps track of clock cycles emulated
; and timers.
;In the debug build, before the fetcher handles the next opcode a user defined function is called.

SPCTrace:
%if DEBUG
    Cmp     dword [clkLeft],0                                                   ;Already executed all clock cycles?
    JLE     SPCTimers                                                           ;   Yes, update timers

SPCBreak:
    ;Call SPCTrace ---------------------------
    ;NOTE: pDebug may overwrite the six values pushed below, which lets the debugger change the
    ; emulator state.  They are popped back after the call.  On x86 they are its stack arguments, and
    ; on x64 DbgCall passes their addresses instead, since Win64 passes arguments in registers.

    AlignRawCallBegin 6*PTRSIZE                                                 ;6 Pushes follow, see its own doc
    Mov     EBX,[t0Step]                                                        ;Pass down counters (zero-extended into a full pointer-
    Push    PBX                                                                 ; sized slot, only the low 4 bytes carry real data)
    CmpPSW                                                                      ;DL = PSW
    ShR     ECX,8                                                               ;CL = X
    Push    PTRKW [regSP]                                                       ;Pass SP
    Push    PDX                                                                 ; ""  PSW
    Push    PCX                                                                 ; ""  X
    Push    PAX                                                                 ; ""  YA
    Push    PSI                                                                 ; ""  PC

    Mov     EAX,[t64kHz]                                                        ;Pass number of cycles left until 64kHz increase
    Mov     CL,CPU_CYC
    Div     CL
    Mov     [PSP+5*PTRSIZE+3],AL                                                ;5 pointer-sized slots down + byte 3 of the counters slot
                                                                                ; (x86:[ESP+23], x64:[PSP+43] - same formula, either width)

    DbgCall [pDebug],6                                                          ;Call tracing routine

    ;Update registers ------------------------
    Pop     PAX                                                                 ;Pop PC
    Mov     SI,AX
    Pop     PAX                                                                 ;Pop YA
    And     EAX,0FFFFh
    Pop     PCX                                                                 ;Pop X
    MovZX   ECX,CL
    ShL     ECX,8
    Pop     PDX                                                                 ;Pop PSW
    ExpPSW
    Pop     PDX                                                                 ;Pop SP
    Mov     [regSP],DX
    Pop     PDX
    AlignRawCallEnd

    LoadPtr PBP,SPCExit
    Mov     PDI,[pAPURAM]                                                       ;Restore PDI
    XOr     EDX,EDX                                                             ;Reset DH since timers have already been handled

    Test    byte [dbgOpt],SPC_HALT | SPC_RETURN
    JNZ     SPCTimers

    Test    byte [dbgOpt],SPC_TRACE
    JNZ     .Trace
        LblSt   pOpFetch,SPCFetch

    .Trace:
    Mov     PBP,[pOpFetch]                                                      ;Restore PBP
%endif

    ;Each opcode handler has already taken its clock cycles off clkLeft.  If more cycles need to be
    ; emulated before updating timer 2, then get the next opcode and emulate it.  To emulate, each
    ; opcode handler is aligned on a page boundary.  An instruction opcode acts as an index to this
    ; 64K table of functions, and is used to jump directly to the handler without needing to use a
    ; jump table.

SPCFetch:                                                                       ;All opcode handlers return to this point
    Test    byte [scr700stf],20h
    JZ      .No700

    And     byte [scr700stf],~20h
    Call    RunScript700,1

    .No700:
    Cmp     dword [clkLeft],0                                                   ;Already executed all clock cycles?
    JLE     SPCTimers                                                           ;   Yes, update timers

    Test    byte [apuCbMask],CBE_S700FCH
    JZ      .NoCallback

    Mov     PDX,[apuCbFunc]
    Test    PDX,PDX
    JZ      .NoCallback
        Push    PAX,PCX                                                         ;STDCALL is destroy PAX,PCX,PDX

        Mov     PCX,[pAPURAM]
        Mov     EAX,[PCX]
        Mov     [PCX+APURAMSIZE],EAX

        Mov     EAX,[PSI]
        ExCall  PDX,CBE_S700FCH,EAX,0,PSI
        Mov     EDX,EAX
        Pop     PCX,PAX

        And     DL,FCH_PAUSE
        Test    DL,FCH_HALT                                                     ;Exit emulation?
        JZ      .NextCallback                                                   ;   No

        And     DL,~FCH_HALT
        Mov     DH,[envFlag]                                                    ;Update disable envelope flags
        And     DH,~FCH_PAUSE
        Or      DH,DL
        Mov     [envFlag],DH

        Mov     EDX,[clkExec]                                                   ;Substitute clkTotal to processed clocks,
        Sub     EDX,[clkLeft]                                                   ;to terminate EmuSPC at next SPCTimers
        Mov     [clkTotal],EDX
        Jmp     SPCTimers

    .NextCallback:
        And     byte [envFlag],~FCH_PAUSE

        Test    DL,FCH_NOP                                                      ;Skip opecode?
        JZ      .NoCallback                                                     ;   No

        Mov     PDX,[opcOfs]                                                    ;NOP
        Jmp     PDX

    .NoCallback:
    MovZX   EDX,byte [PSI]                                                      ;Get next opcode
    IdxLd   Mov,PDX,opcOfs,PDX*PTRSIZE                                          ;Add the base of the emulation table to the opcode
    Inc     PC                                                                  ;Move PC to first operand or next instruction
    Jmp     PDX                                                                 ;Jump to handler

    ;clkExec contains the number of clock cycles we wanted to emulate this round.  By subtracting
    ; clkLeft (which will be a number <= 0) we get the actual number of cycles emulated, which will
    ; be subtracted from the total number to be emulated (clkTotal) and used to update the timers.

SPCTimers:
    Mov     EDX,[clkExec]                                                       ;EDX = Actual number of clock cycles emulated
    Sub     EDX,[clkLeft]

    ;Update timers ---------------------------
    Sub     [t64kHz],EDX                                                        ;Subtract cycles from timer clock.  Has it rolled over?
    JNS     .NoT64Inc                                                           ;   No, do not update timers
        Add     dword [t64kHz],T64_CYC                                          ;Restore timer 2 clock
        Inc     dword [t64Cnt]                                                  ;Increase 64kHz counter

        Mov     BL,[tControl]                                                   ;BL = Control register
        ShL     BL,6                                                            ;Copy timer enable bit into CF
        SbB     byte [t2Step],0                                                 ;Decrease timer step if timer is enabled
        JNC     .NoC2Inc                                                        ;If carry, counter needs to be increased
            Mov     BH,[RAM+t2]                                                 ;Restore the number of steps until counter increase
            Dec     BH
            Mov     [t2Step],BH
            Inc     byte [RAM+c2]                                               ;Increase counter 2
            And     byte [RAM+c2],0Fh                                           ;Only lower 4-bits are operable

%if CNTBK
%if DSPINTEG
            Call    CatchUp                                                     ;Emulate DSP
%else
            LoadPtr PBP,SPCExit                                                 ;Signal the emu to exit so the DSP can catch up
%endif
%endif

        .NoC2Inc:
    .NoT64Inc:
    Sub     [t8kHz],EDX
    JNS     .NoT8Inc
        Add     dword [t8kHz],T8_CYC                                            ;Reset clock pulse counter

        Mov     BL,[tControl]                                                   ;BL = Control register
        ShL     BL,7                                                            ;Copy timer enable bit into CF
        SbB     byte [t1Step],0
        JNC     .NoC1Inc
            Mov     BH,[RAM+t1]
            Dec     BH
            Mov     [t1Step],BH
            Inc     byte [RAM+c1]
            And     byte [RAM+c1],0Fh

%if CNTBK
%if DSPINTEG
            Call    CatchUp
%else
            LoadPtr PBP,SPCExit
%endif
%endif

        .NoC1Inc:
        Add     BL,BL
        SbB     byte [t0Step],0
        JNC     .NoC0Inc
            Mov     BH,[RAM+t0]
            Dec     BH
            Mov     [t0Step],BH
            Inc     byte [RAM+c0]
            And     byte [RAM+c0],0Fh

%if CNTBK
%if DSPINTEG
            Call    CatchUp
%else
            LoadPtr PBP,SPCExit
%endif
%endif

        .NoC0Inc:
    .NoT8Inc:

    Mov     EBX,[t64Cnt]
    Cmp     [t64DSP],EBX                                                        ;Interrupt Script700/DSP every 1Ts
    JE      .NoDSP
        Mov     [t64DSP],EBX

        Test    word [scr700int],-1                                             ;Waiting for ports interrupt?
        JNZ     .CheckInt                                                       ;   Yes
        Test    byte [scr700stf],0Ch                                            ;Waiting for matched port 0?
        JNZ     .CheckPort0                                                     ;   Yes

        Test    dword [scr700cnt],-1                                            ;TimeCount = 0?
        JZ      .No700                                                          ;   Yes
        Sub     dword [scr700cnt],32                                            ;TimeCount -= 32, TimeCount > 0?
        JG      .No700                                                          ;   Yes
        Jmp     .Run700

        .CheckInt:
        Test    byte [scr700stf],0Ch                                            ;Waiting for matched port 0?
        JNZ     .CheckPort0                                                     ;   Yes
        Add     dword [scr700cmp],32                                            ;CmpParam[0] += 32
        Jmp     .No700

        .CheckPort0:
        Add     dword [scr700cmp],32                                            ;CmpParam[0] += 32
        Mov     BL,[outPortCp]                                                  ;BL = OutPort[0]
%ifdef SHVC
        Push    PSI,PDX
        Mov     ESI,-1
        Mov     DL,BL
        Call    ReadPort
        Mov     BL,DL
        Pop     PDX,PSI
%endif
        Cmp     [flushPort],BL                                                  ;FlushPort[0] = BL?
        JNE     .No700                                                          ;   No
        And     byte [scr700stf],~0Ch                                           ;Status Flags &= ~0Ch
        Or      byte [scr700stf],02h                                            ;Status Flags |= 02h

        .Run700:
        Call    RunScript700,0                                                  ;Run Script700 emulation

        .No700:
%if INTBK && DSPINTEG
        Test    byte [dbgOpt],SPC_NODSP
        JNZ     .NoDSP

        Call    CatchUp                                                         ;Emulate DSP
%endif

    .NoDSP:

    ;After the timers are updated, subtract the number of cycles emulated from the total number
    ; passed in.  If we've emulated all clock cycles requested by the caller, then quit.  Otherwise
    ; add another 32 and return to the fetcher.

    Sub     [clkTotal],EDX                                                      ;Already executed all clock cycles?
    JLE     SPCExit                                                             ;   Yes, quit

    Mov     BX,AX                                                               ;Save SPC.A, SPC.Y

    Mov     EAX,[t64kHz]                                                        ;If clkTotal > t64kHz, clkExec = t64kHz
    Sub     EAX,[clkTotal]                                                      ; else clkExec = clkTotal
    CDQ
    And     EAX,EDX
    Add     EAX,[clkTotal]

    Mov     [clkExec],EAX                                                       ;Save cycles to want to execute this lap
    Mov     [clkLeft],EAX

    Mov     AX,BX                                                               ;Restore SPC.A, SPC.Y
    Jmp     PBP                                                                 ;Return to fetcher


;===================================================================================================
;Counter Speed Hack
;
;Modifies the up counters so the next counter to increase will increase on the next 64kHz pulse.
;This guarantees the program will never have to poll the counters more than four consecutive times,
; which greatly increases emulation speed.
;
;NOTE: With SPEED = 1, notes sound unreliably in some songs, for a reason not yet found (SleepHack
; may run there, since a change to it changes the sound).  The cycles skipped by both hacks do not
; count toward Script700 waits either, so keep SPEED = 0 for normal use.
;
;In:
;   PBX-> Counter just read ($FD-$FF)
;
;Out:
;   Counter = 0
;
;Destroys:
;   nothing

%if SPEED
CntHack:

    Test    byte [PBX],-1                                                       ;Is counter > 0?
    JNZ     .Reset                                                              ;   Yes, no need to speed up then

    Test    byte [tControl],7                                                   ;Are any timers enabled?
    JZ      .Reset                                                              ;   No, there is no counter to wait for
        Push    PAX,PCX,PDX

        ;This code was added because some games repeatedly check or keep a running total of the number
        ; of counter increases.  If more than 64 machine cycles go by between counter reads, we will
        ; assume that the program is doing other things besides polling the counter, and essentially
        ; disable the speed hack.

        Mov     EAX,[t64Cnt]
        Sub     EAX,[oldT64]
        Cmp     EAX,(64 * CPU_CYC) / T64_CYC                                    ;Wait for no more than 64 machine cycles
        Mov     EAX,[t64Cnt]
        Mov     [oldT64],EAX
        JA      .NoHack

        ;Since we do not know which timers the program is using, the emulator breaks on all counter
        ; increases.  Because of this, the hack needs to advance the next closest counter, regardless
        ; of which counter is actually being read.  So the first step is to figure out how many clock
        ; cycles are needed for each counter to increase, then choose the smallest value.
        ;
        ;Basically the following statement is used to convert each counter to cycles.  If the timer
        ; is turned off, 2^32-1 is returned to guarentee that it is not chosen as a valid value.
        ;
        ; if (APURAM.control & 1)
        ;    EDX = t0Step * T8_CYC + t8kHz; //T64_CYC for timer 2
        ; else
        ;    EDX = 0FFFFFFFFh;

        MovZX   ECX,byte [t2Step]                                               ;Get up counter 2
        XOr     EDX,EDX
        ShL     ECX,7                                                           ;ECX *= 128
        Test    byte [tControl],4                                               ;Is the timer enabled?
        SetNZ   DL                                                              ;   Yes, EDX will = 0, -1 otherwise
        LEA     ECX,[ECX*2+ECX]                                                 ;ECX *= 3 (384 = T64_CYC)
        Dec     EDX
        Add     ECX,[t64kHz]                                                    ;ECX += t64kHz
        Or      EDX,ECX                                                         ;EDX = -1 or cycles needed to increase counter 2

        MovZX   ECX,byte [t1Step]                                               ;Do the same for counter 1
        XOr     EAX,EAX
        ShL     ECX,10                                                          ;ECX *= 1024 (128*8)
        Test    byte [tControl],2
        SetNZ   AL
        LEA     ECX,[ECX*2+ECX]                                                 ;ECX *= 3 (3072 = T8_CYC)
        Dec     EAX
        Add     ECX,[t8kHz]
        Or      EAX,ECX

        Cmp     EAX,EDX                                                         ;Does counter 1 have less time than counter 2?
        JB      .Cnt1                                                           ;   Yes, leave EAX with counter 1
            Mov     EAX,EDX                                                     ;EAX = Clocks left until counter 2 increases
        .Cnt1:

        MovZX   ECX,byte [t0Step]                                               ;And for counter 0
        XOr     EDX,EDX
        ShL     ECX,10
        Test    byte [tControl],1
        SetNZ   DL
        LEA     ECX,[ECX*2+ECX]
        Dec     EDX
        Add     ECX,[t8kHz]
        Or      EDX,ECX

        Cmp     EAX,EDX                                                         ;Does counter 1 or 2 have less time than counter 0?
        JB      .Cnt2
            Mov     EAX,EDX
        .Cnt2:

        ;Once we've figured out the least number of cycles needed for a counter increase, we need to
        ; make sure we have enough total cycles left to emulate.  Then make sure we have enough cycles
        ; to increase the 64kHz timer.

        Cmp     EAX,[clkTotal]                                                  ;Are there enough clocks left for shortest cnt to inc?
        JB      .Clk
            Mov     EAX,[clkTotal]                                              ;   No, change EAX to the # of cycles left to emulate
        .Clk:

        Cmp     EAX,T64_CYC                                                     ;Are there enough cycles for a 64kHz pulse?
        JB      .NoHack                                                         ;   No, quit since nothing will be modified

        ;Now's the time to actually skip emulating clock cycles.  All we care about are 64kHz timer
        ; increases, so first we divide the number of cycles to skip by T64_CYC and throw away the
        ; remainder.  The number of pulses are added to T64Cnt, as if they really were emulated.
        ; The pulses are then subtracted from t2Step.  Next the number of pulses is divided by 8 to
        ; give us the number of 8kHz pulses to skip.  Since up to 7 64kHz pulses could occur before
        ; one 8kHz pulse, the remainder is converted back into clock cycles and subtracted from t8kHz.
        ; Finally, the total number of cycles skipped is subtracted from clkTotal.
        ;
        ; T64Cnt += EAX / T64_CYC;
        ; t2Step -= EAX / T64_CYC;                       //# of 64kHz pulses
        ; t8kHz -= ((EAX % T8_CYC) / T64_CYC) * T64_CYC; //Fraction of 8kHz pulses
        ; t0Step -= EAX / T8_CYC;                        //# of 8kHz pulses
        ; clkTotal -= EAX - (EAX % T64_CYC);             //Actual cycles skipped

        XOr     EDX,EDX                                                         ;EAX = # of 64kHz pulses
        Mov     ECX,T64_CYC
        Div     ECX

        Add     [t64Cnt],EAX                                                    ;Add pulses to 64kHz counter
        Sub     [t2Step],AL                                                     ;Subtract pulses from up counter 2
        Mov     dword [t64DSP],-1

        Mov     EDX,EAX
        Mov     ECX,EAX
        And     EAX,7                                                           ;EAX = # of cycles to be subtracted from 8kHz timer
        ShR     EDX,3                                                           ;EDX = # of 8kHz pulses to be subtracted from up 0 & 1
        ShL     EAX,7
        ShL     ECX,7
        LEA     EAX,[EAX*2+EAX]
        LEA     ECX,[ECX*2+ECX]                                                 ;ECX = Total number of emulated clock cycles skipped

        Sub     [t8kHz],EAX
        Sub     [t0Step],DL
        Sub     [t1Step],DL
        Sub     [clkTotal],ECX

        Pop     PDX,PCX,PAX
        Ret

        .NoHack:
        Pop     PDX,PCX,PAX
        Ret

    .Reset:
    Mov     byte [PBX],0
    Ret
%endif


;===================================================================================================
;Sleep Speed Hack
;
;Simulates executing the SLEEP instruction x times by reducing clkTotal to less than one SLEEP, and
; updating all timers and counters accordingly.
;
;In:
;   nothing
;
;Destroys:
;   EDX

%if SPEED
SleepHack:
    Push    PAX,PCX

    Mov     EAX,[clkTotal]                                                      ;EAX = Total cycles left to emulate, less the cycles that
    Add     EAX,[clkLeft]                                                       ; have been emulated in this lap
    Sub     EAX,[clkExec]
    XOr     EDX,EDX
    Mov     ECX,3*CPU_CYC
    Div     ECX                                                                 ;EAX = # of SLEEP instructions that can be emulated
    Sub     [clkTotal],EDX                                                      ;clkTotal = Cycles emulated in this lap and skipped, for
    Mov     [clkExec],EDX                                                       ; the timers below
    Mov     [clkLeft],EDX

    ;Timers 0 and 1 --------------------------
    Mov     EAX,[clkTotal]
    XOr     EDX,EDX
    Mov     ECX,T8_CYC
    Div     ECX                                                                 ;EAX = # of 8kHz cycles

    Sub     [t8kHz],EDX
    JNS     .No8Inc
        Add     dword [t8kHz],T8_CYC
        Inc     EAX

    .No8Inc:
    Push    PAX
    Test    byte [tControl],1                                                   ;Is timer 0 enabled?
    JZ      .NoT0                                                               ;   No, its up counter does not move

    MovZX   EDX,byte [t0Step]
    Sub     EDX,EAX                                                             ;EDX = Steps left, if the counter does not increase
    JNS     .NoC0Inc
        Not     EDX
        Mov     EAX,EDX                                                         ;EAX = Pulses past the 1st increase
        XOr     EDX,EDX

        MovZX   ECX,byte [RAM+t0]
        Dec     CL                                                              ;ECX = Divisor, 1-256 (0 means 256)
        Inc     ECX
        Div     ECX
        Inc     EAX                                                             ;EAX = Number of increases

        Add     [RAM+c0],AL
        And     byte [RAM+c0],0Fh

        Mov     CL,DL
        Mov     DL,[RAM+t0]
        Dec     DL                                                              ;DL = Steps left until the next increase
        Sub     DL,CL

    .NoC0Inc:
    Mov     [t0Step],DL

    .NoT0:
    Pop     PAX
    Test    byte [tControl],2                                                   ;Is timer 1 enabled?
    JZ      .NoT1                                                               ;   No, its up counter does not move

    MovZX   EDX,byte [t1Step]
    Sub     EDX,EAX                                                             ;EDX = Steps left, if the counter does not increase
    JNS     .NoC1Inc
        Not     EDX
        Mov     EAX,EDX                                                         ;EAX = Pulses past the 1st increase
        XOr     EDX,EDX

        MovZX   ECX,byte [RAM+t1]
        Dec     CL                                                              ;ECX = Divisor, 1-256 (0 means 256)
        Inc     ECX
        Div     ECX
        Inc     EAX                                                             ;EAX = Number of increases

        Add     [RAM+c1],AL
        And     byte [RAM+c1],0Fh

        Mov     CL,DL
        Mov     DL,[RAM+t1]
        Dec     DL                                                              ;DL = Steps left until the next increase
        Sub     DL,CL

    .NoC1Inc:
    Mov     [t1Step],DL

    .NoT1:

    ;Timer 2 ---------------------------------
    Mov     EAX,[clkTotal]
    XOr     EDX,EDX
    Mov     ECX,T64_CYC
    Div     ECX

    Sub     [t64kHz],EDX
    JNS     .No64Inc
        Add     dword [t64kHz],T64_CYC
        Inc     EAX

    .No64Inc:
    Add     [t64Cnt],EAX                                                        ;Count the pulses, as SPCTimers does, so the DSP catches up
    Mov     dword [t64DSP],-1                                                   ; at the next 64kHz pulse

    Test    byte [tControl],4                                                   ;Is timer 2 enabled?
    JZ      .NoT2                                                               ;   No, its up counter does not move

    MovZX   EDX,byte [t2Step]
    Sub     EDX,EAX                                                             ;EDX = Steps left, if the counter does not increase
    JNS     .NoC2Inc
        Not     EDX
        Mov     EAX,EDX                                                         ;EAX = Pulses past the 1st increase
        XOr     EDX,EDX

        MovZX   ECX,byte [RAM+t2]
        Dec     CL                                                              ;ECX = Divisor, 1-256 (0 means 256)
        Inc     ECX
        Div     ECX
        Inc     EAX                                                             ;EAX = Number of increases

        Add     [RAM+c2],AL
        And     byte [RAM+c2],0Fh

        Mov     CL,DL
        Mov     DL,[RAM+t2]
        Dec     DL                                                              ;DL = Steps left until the next increase
        Sub     DL,CL

    .NoC2Inc:
    Mov     [t2Step],DL

    .NoT2:

    Mov     EAX,[clkLeft]
    Mov     [clkTotal],EAX

    Pop     PCX,PAX

Ret
%endif

;===================================================================================================
;Macros

;===================================================================================================
;Load pointers
;   Load DPI or ABSL (aliases for EBX) with the value needed by the instruction.

;The Direct Page base address (RAM, or RAM + 100h if PSW.P=1) is loaded into PBX.
; On x64, the value is resolved from the current [PSW+P] each time, so there is no cached state that
; could retain stale data (see the notes for SPCFlags STRUC).  This differs from the previous revision,
; which cached the value in the pDPage variable and required re-synchronization whenever P could change
; (Opc20/Opc40/ExpPSW).
; On x86, this behavior is identical to the packed pointer loading in the pre-porting baseline (see the
; STRUC notes).  Only PBX is updated.
%macro DPBase 0
%ifdef WIN64
    MovZX   EBX,byte [PSW+P]
    ShL     EBX,8
    Add     PBX,RAM
%else
    Mov     EBX,dword [PSW+P-1]
%endif
%endmacro

;On x86, the four loaders below write EBX whole and then OR in the Direct Page base, instead of
; writing BL after DPBase, since addressing through EBX right after a BL write stalls on P6/Core2.
; The low byte of [PSW+P-1] is byte 3 of B, which only FixSPC writes (as 0), so the OR sets BL.

;dp - Load DPI with the 8-bit immediate value
%macro Ldp 0
%ifdef WIN64
    DPBase                                                                      ;PBX -> Direct Page 0 or 1
    Mov     BL,[OP1]                                                            ;BL = Location in DP
%else
    MovZX   EBX,byte [OP1]                                                      ;EBX = Location in DP
    Or      EBX,dword [PSW+P-1]                                                 ;PBX -> Direct Page 0 or 1, plus location
%endif
%endmacro

;[OP2] - Refresh the copy of $0000 at $10000 before reading the 2nd operand
;   When the instruction starts at $FFFE, PC is $FFFF and the 2nd operand lies past $FFFF, where it
;   must wrap to $0000.  LRAM calls this, and instructions that read OP2 without LRAM call it
;   directly.
%macro LOP2 0
    Cmp     PC,0FFFFh
    JNE     %%Done
        Mov     CL,[RAM]
        Mov     [RAM+APURAMSIZE],CL
    %%Done:
%endmacro

;dp - Load DPI with the 2nd 8-bit immediate value
%macro Ldp2 0
%ifdef WIN64
    DPBase
    LOP2
    Mov     BL,[OP2]
%else
    LOP2
    MovZX   EBX,byte [OP2]
    Or      EBX,dword [PSW+P-1]
%endif
%endmacro

;(X) - Load DPI with the value in X
%macro LX 0
%ifdef WIN64
    DPBase
    Mov     BL,X
%else
    MovZX   EBX,X
    Or      EBX,dword [PSW+P-1]
%endif
%endmacro

;(Y) - Load DPI with the value in Y
%macro LY 0
%ifdef WIN64
    DPBase
    Mov     BL,Y
%else
    MovZX   EBX,Y
    Or      EBX,dword [PSW+P-1]
%endif
%endmacro

;dp+X - Load DPI with the 8-bit immediate value + X
%macro LdpX 0
    Ldp
    Add     BL,X
%endmacro

;dp+Y - Load DPI with the 8-bit immediate value + Y
%macro LdpY 0
    Ldp
    Add     BL,Y
%endmacro

;abs+? - Load PBX with the RAM base for an absolute address
;   A 16-bit operand read when PC is $FFFF wraps to $0000 through the copy at $10000, which LOP2
;   refreshes only in that case.  RAM (PDI) always holds the RAM base while an opcode runs.
%macro LRAM 0
    Mov     PBX,RAM
    LOP2
%endmacro

;abs - Load ABSL with the 16-bit immediate value
%macro Labs 0
    LRAM
    Mov     BX,[OP1]
%endmacro

;abs+X - Load ABSL with the 16-bit immediate value + X
%macro LabsX 0
    LRAM
    Mov     BL,X
    Add     BX,[OP1]
%endmacro

;abs+Y - Load ABSL with the 16-bit immediate value + Y
%macro LabsY 0
    LRAM
    Mov     BL,Y
    Add     BX,[OP1]
%endmacro

;[dp+?] - (dp+?+1)(dp+?)
;   Do not obtain 16bit values beyond the address of direct page.  The pointer read is not passed
;   to CheckIO, since Script700 port waits only count a port value used as data, not one read to
;   form an address.
;   A pointer byte read from a counter ($00FD-$00FF) still clears it, as any read does.
%macro Ladp 0
    Cmp     BX,0FCh                                                             ;Does the pointer touch a counter ($00FC-$00FF)?
    JB      %%Read1                                                             ;   No
    Cmp     BX,0FFh
    JA      %%Read1                                                             ;   No
        Mov     CL,[DPI]                                                        ;CL = Low byte
        Cmp     BL,0FDh                                                         ;Is it a counter?
        JB      %%NoLow                                                         ;   No
            Mov     byte [DPI],0                                                ;   Yes, reading it clears it

        %%NoLow:
        Inc     BL                                                              ;BX -> High byte, wrapping within page 0
        Cmp     BL,0FDh                                                         ;Is it a counter?
        JB      %%Read2                                                         ;   No ($00 when the pointer is at $00FF)
            XChg    BH,[DPI]                                                    ;   Yes, BH = High byte and the counter is cleared, as BH
            Mov     BL,CL                                                       ;    was 0 in page 0
            Jmp     %%Done

    %%Read1:
    Mov     CL,[DPI]
    Inc     BL

    %%Read2:
    Mov     BH,[DPI]
    Mov     BL,CL

    %%Done:
%endmacro

;[dp+X] - Load ABSL with the 16-bit value at [dp+X]
%macro LadpX 0
    LdpX
    Ladp
%endmacro

;[dp]+Y - Load ABSL with the 16-bit value at [dp] + Y
%macro LadpY 0
    Ldp
    Ladp
    Add     BL,Y
    AdC     BH,0
%endmacro

;[abs+X] - Load ABSL with abs+X, the address of the 16-bit pointer
;   The pointer itself can sit at $FFFF whatever PC is, so the copy of $0000 at $10000 is always
;   refreshed here, not only through LOP2.
%macro LaabsX 0
    Mov     PBX,RAM
    Mov     CL,[RAM]
    Mov     [RAM+APURAMSIZE],CL
    Mov     BL,X
    Add     BX,[OP1]
%endmacro

;mem.bit - Load ABSL with the first 13-bits of the immediate value, and DL with the last 3
;   ABSL-> byte in mem $0000-$1FFF
;   DL  -> bit in byte
%macro Lmbit 0
    Labs
    Mov     DL,BH
    ShR     DL,5
    And     BH,1Fh
%endmacro


;===================================================================================================
;Get flags from CPU
;   The x86 CPU updates its flags with the execution of each instruction.  So these macros update
;   the PSW with the x86 equivilants.
;
;Get Carry flag
%macro GetC 0
    SetC    [PSW+CF]
%endmacro

;Get Not Carry flag
%macro GetCs 0
    SetNC   [PSW+CF]
%endmacro

;Get Negative and Zero flags
%macro GetNZ 0
    SetS    [PSW+N]
    SetZ    [PSW+Z]
%endmacro

;Get Negative, Zero, and Carry flags
%macro GetNZC 0
    GetC
    GetNZ
%endmacro

;Get Negative, Zero, and Not Carry flags (for compare instructions)
%macro GetNZCs 0
    GetCs
    GetNZ
%endmacro

;Get Negative, Overflow, and Zero flags
%macro GetNVZ 0
    GetNZ
    SetO    [PSW+V]
%endmacro

;Get Negative, Overflow, Zero, and Carry flags (for ADDW, which sets H itself)
%macro GetNVZC 0
    GetC
    GetNVZ
%endmacro

;Get Negative, Overflow, Zero, and Not Carry flags (for SUBW, which sets H itself)
%macro GetNVZCs 0
    GetCs
    GetNVZ
%endmacro

;Get Negative, Overflow, Half-Carry, Zero, and Carry flags (for addition instructions)
%macro GetNVHZC 0
    GetC
    GetNVZ

%if HALFC
    Mov     DH,AH
    LAHF                                                                        ;NOTE: x64 needs CPUID LAHF-LM (missing on the
    ShL     AH,4                                                                ; earliest AMD64/EM64T CPUs), on hold for now
    SetC    [PSW+H]
    Mov     AH,DH
%endif
%endmacro

;Get Negative, Overflow, Half-Carry, Zero, and Not Carry flags (for subtraction instructions)
%macro GetNVHZCs 0
    GetCs
    GetNVZ

%if HALFC
    Mov     DH,AH
    LAHF                                                                        ;NOTE: x64 needs LAHF-LM (see GetNVHZC)
    ShL     AH,4
    SetNC   [PSW+H]
    Mov     AH,DH
%endif
%endmacro


;===================================================================================================
;Memory checkers
;   Certain sections of memory cannot be written to or read from, or trigger events when read or
;   modified.  This is the part that really slows emulation down, for every instruction involving
;   memory multiple checks have to be performed.
;
;Peform functions when specific memory locations have been modified.
;   Opt - bit-7 ROM checking needs to be performed
;         bit-0 Data written was 16-bit
%macro WrPost 1

%if %1 & 80h
    Cmp     BX,ipl                                                              ;Was memory in the IPL ROM region modified?
    JAE     %%WROM                                                              ;   Yes
%endif

    Dec     BH
    Cmp     BX,0FFF0h                                                           ;Was a function register written to?

%if DEBUG
    JAE     %%WReg                                                              ;   Yes, jump to handler
        Jmp     PBP                                                             ;   No, jump to next opcode
    %%WReg:
%else
    JB      SPCFetch
%endif

        Mov     CL,BL                                                           ;PBX -> Function register handler
        And     CL,0Fh
        MovZX   EBX,CL
        IdxLd   Mov,PBX,fncOfs,PBX*PTRSIZE

    %if %1 & 1
        Push    PBX                                                             ;Save low function register handler
        Inc     CL                                                              ;Jump to next function register
        MovZX   EBX,CL
        IdxLd   Mov,PBX,fncOfs,PBX*PTRSIZE
        LoadPtr PBP,Func0+10h
    %endif

        Jmp     PBX

%if %1 & 80h
    %%WROM:
%if IPLW
        Test    byte [tControl],80h                                             ;Is ROM reading enabled?
%if DEBUG
        JZ      %%WNext                                                         ;   No, write was okay
%else
        JZ      SPCFetch
%endif
%endif

            Sub     BX,ipl                                                      ;Convert BX to index within IPL ROM region
            MovZX   EBX,BX

%if IPLW
            Mov     CL,[PBX+RAM+ipl]                                            ;Get the byte written
            IdxSt   Mov,extraRAM,PBX,CL
            IdxLd   Mov,CL,iplROM,PBX                                           ;Replace ROM byte
%else
            IdxLd   Mov,CL,extraRAM,PBX
%endif

            Mov     [PBX+RAM+ipl],CL

%if DEBUG
        %%WNext:
        Jmp     PBP
%else
        Jmp     SPCFetch
%endif
%endif
%endmacro

;Perform functions when specific memory locations have been read
;   Opt - bit-1 Next instruction should be fetched after check
;         bit-0 Data read was 16-bit

%macro ResetCnt 0
    Inc     BH                                                                  ;PBX -> Counter
%if SPEED
    Call    CntHack                                                             ;Call speed hack
%else
    Mov     byte [PBX],0                                                        ;Reset counter
%endif
%endmacro

%macro CheckDSP 1
%if DSPBK && DSPINTEG
    Cmp     BX,0F3h
%if %1 & 4                                                                      ;16 bits (RD16)
    JE      %%F3
    Cmp     BX,0F2h                                                             ;A 16-bit read at $F2 also reads $F3
%endif
    JNE     %%NotF3

    %%F3:
        Call    CatchUp

    %%NotF3:
%endif
%endmacro

;===================================================================================================
;Check Whether a Script700 Port-Wait Condition is Satisfied
;
;In:
;   BX = SPC700 address just read
;   CL = Port the script waits for (80h + port number), from scr700int
;
;Out:
;   ZF = 1 when the wait is satisfied, 0 otherwise
;   CL = 0 when the wait is satisfied, kept otherwise, so CatchPortW can pass it on to its 2nd call

PROC CatchPort

    Cmp     BX,00F4h                                                            ;Is read target address $F4-$F7?
    JB      .NoHit                                                              ;   No, done (ZF = 0)
    Cmp     BX,00F7h
    JA      .NoHit

    Add     CL,74h                                                              ;CL = $F4-$F7, the port waited for, as CL is 80h-83h
    Cmp     CL,BL                                                               ;Waiting for ports interrupt?
    JE      .Hit
        Sub     CL,74h                                                          ;   No, restore CL, leaving ZF = 0 since CL is not 0
        Jmp     .NoHit

    .Hit:
    Mov     byte [scr700int],0                                                  ;Interrupt Input = 0
    Or      byte [scr700stf],20h                                                ;Status Flags |= 20h
    XOr     CL,CL                                                               ;CL = 0

    .NoHit:

ENDP

%macro CatchPortB 0
    Mov     CL,[scr700int]
    Test    CL,CL                                                               ;Enable ports interrupt?
    JZ      %%NoInt                                                             ;   No
        Call    CatchPort

    %%NoInt:
%endmacro

%macro CatchPortW 1
    Mov     CL,[scr700int]
    Test    CL,CL                                                               ;Enable ports interrupt?
    JZ      %%NoInt                                                             ;   No
    Call    CatchPort
    JZ      %%NoInt
        Inc     BL                                                              ;The 2nd byte stays in the direct page (RD16 only)
        Call    CatchPort
        Dec     BL                                                              ;Restore BX.  BH is untouched, as Inc wraps BL alone

    %%NoInt:
%endmacro

%macro CheckIO 1
%if %1 & 2
    CheckDSP    %1

%if %1 & 4                                                                      ;16 bits (RD16)
    CatchPortW  %1
%else                                                                           ;8 bits, including RA, so a byte read
    CatchPortB                                                                  ; does not also count as reading the next port
%endif
%endif
%endmacro

%macro BreakDSP 0
%if DSPBK && (DSPINTEG == 0)
    Cmp     BX,0FFF3h
    JNE     %%NotF3
        Push    PAX
        LoadPtr PBP,SPCExit
        Mov     EAX,[clkLeft]
        Add     [clkExec],EAX
        Sub     [clkLeft],EAX
        Pop     PAX

    %%NotF3:
%endif
%endmacro

%macro RdPost 1
    Dec     BH
    BreakDSP

%if %1 & 1
    ;NOTE: A 16-bit read also reads BL+1 in the same page, so a counter there is reset too.  BX is
    ; 0FFFCh-0FFFEh exactly when BL+1 is a counter in page 0 (BL=0FFh wraps to 00h, not a counter).
    Cmp     BX,0FFFCh
    JB      %%NoHigh
    Cmp     BX,0FFFEh
    JA      %%NoHigh
        Inc     BL
        ResetCnt
        Dec     BH
        Dec     BL
    %%NoHigh:
%endif

    Cmp     BX,0FFFDh                                                           ;Was a counter read from?

%if %1 & 2
%if DEBUG
    JAE     %%RNext                                                             ;   Yes
        Jmp     PBP                                                             ;Jump back to fetch
    %%RNext:
    ResetCnt
    Jmp     PBP
%else
    JB      SPCFetch
    ResetCnt
    Jmp     SPCFetch
%endif
%else
    JB      %%RNext                                                             ;   No, continue with opcode
    ResetCnt
    %%RNext:
%endif
%endmacro


;===================================================================================================
;Clean up after executing an instruction
;   Updates flags to reflect instruction, checks memory read/writes, and decreases the clock counter
;   the number of cycles it takes for the instruction to execute on the SPC700.  If the opcode has
;   any operands, PC is moved past them.
;
;   %1 = Number of clock cycles instruction takes to execute
;   %2 = Number of bytes in expression
;   %3 = Check memory
;        01h - perform post write checking
;        02h - perform post read checking
;        04h - 16-bit operation
;        08h - check absolute address
;   %4 = Flags to be updated
;        NZ, NZC(s), NVZ, NVZC(s)
%macro CleanUp 2-*
    %if %0 >= 4                                                                 ;Is flag paramater not blank?
        Get%4                                                                   ;   Yes, get modified flags
    %endif

    Sub     dword [clkLeft],%1*CPU_CYC                                          ;Subtract cycles instruction takes to execute

    %if %2 == 2                                                                 ;Move PC past the operand bytes.  One 'Add' replaces
        Inc     PC                                                              ; two 'Inc's.  Its flag changes do not matter, since
    %elif %2 > 2                                                                ; the 'Sub' above already overwrote the flags.
        Add     PC,%2-1
    %endif

    %if %0 >= 3                                                                 ;Is memory check parameter not blank?
        %ifidn %3,na                                                            ;Is parameter equal to nothing (0)?
%if DEBUG
            Jmp     PBP                                                         ;   Yes, fetch next opcode
%else
            Jmp     SPCFetch
%endif
        %endif

        %if %3 & 1                                                              ;Is write check bit in parameter set?
            %if %3 & 8                                                          ;Is it possible to write to IPL ROM region?
                WrPost  80h                                                     ;   Yes, check for ROM writes
            %else                                                               ;   No, just check for function register writes
                %if %3 & 4                                                      ;Was a 16-bit value written?
                    WrPost  1                                                   ;   Yes
                %else
                    WrPost  0                                                   ;   No
                %endif
            %endif
        %endif

        %if %3 & 2                                                              ;Is read check bit in parameter set?
            %if %3 & 4
                RdPost  3
            %else
                RdPost  2
            %endif
        %endif
    %else
%if DEBUG
        Jmp     PBP                                                             ;   No, grab next opcode
%else
        Jmp     SPCFetch
%endif
    %endif
%endmacro


;===================================================================================================
;Stack Operations

;Pop byte off stack
;   Val - r/m to pop
%macro PopB 1
    Inc     byte [regSP]                                                        ;Increase SP
    Mov     PBX,[regSP]                                                         ;PBX -> Current stack position
    Mov     %1,[PBX]                                                            ;Get value from stack
%endmacro

;Pop word off stack
;   Val - r/m to pop
%macro PopW 1
    Mov     PBX,[regSP]                                                         ;PBX -> Current stack position
    Inc     BL                                                                  ;Increase SP
    Mov     DL,[PBX]                                                            ;Get value from stack (LOW)
    Inc     BL                                                                  ;Increase SP
    Mov     DH,[PBX]                                                            ;Get value from stack (HIGH)
    Mov     [regSP],PBX
    Mov     %1,DX
%endmacro

;Push byte onto stack
;   Val - r/m to push
%macro PushB 1
    Mov     PBX,[regSP]                                                         ;PBX -> Current stack position
    Dec     byte [regSP]                                                        ;Decrease SP
    Mov     [PBX],%1                                                            ;Put value in stack
%endmacro

;Push word onto stack
;   Val - r/m to push
%macro PushW 1
    Mov     DX,%1
    Mov     PBX,[regSP]                                                         ;PBX -> Current stack position
    Mov     [PBX],DH                                                            ;Put value in stack (HIGH)
    Dec     BL                                                                  ;Decrease SP
    Mov     [PBX],DL                                                            ;Put value in stack (LOW)
    Dec     BL                                                                  ;Decrease SP
    Mov     [regSP],PBX
%endmacro


;===================================================================================================
;Opcode Handlers
;
;Ins - Desc
; Flags
;Form
;
;Ins:   Mnemonic for instruction
;
;Desc:  Long name for instruction
;
;Flags: Results of flag after execution
;       ? - Unknown
;       * - Reflects result of instruction
;       0 - Clear
;       1 - Set
;
;Form:  Format implemented
;
;===================================================================================================
;Once the table is built, entrance can be called indirectly at EmuSPC.
;
;Upon entrance to an opcode handler, the registers will be:
;   AL  = SPC.A
;   AH  = SPC.Y
;   EBX = ?
;   CL  = ?
;   CH  = SPC.X
;   PDX-> Entry point of current opcode handler
;   SI  = SPC.PC+1
;   PSI-> First byte after opcode
;   PDI-> Base of SPC RAM
;   PBP-> SPCFetch (SPCTrace if debugging is enabled)
;
;   CL, EDX, and EBX may be freely modified.  All other registers must reflect the results of the
;   operation or remain unchanged.
;
;===================================================================================================
;Opcodes:
;
;   00 NOP     10 BPL     20 CLRP    30 BMI     40 SETP    50 BVC     60 CLRC    70 BVS
;   01 TCALL   11 TCALL   21 TCALL   31 TCALL   41 TCALL   51 TCALL   61 TCALL   71 TCALL
;   02 SET1    12 CLR1    22 SET1    32 CLR1    42 SET1    52 CLR1    62 SET1    72 CLR1
;   03 BBS     13 BBC     23 BBS     33 BBC     43 BBS     53 BBC     63 BBS     73 BBC
;   04 OR      14 OR      24 AND     34 AND     44 EOR     54 EOR     64 CMP     74 CMP
;   05 OR      15 OR      25 AND     35 AND     45 EOR     55 EOR     65 CMP     75 CMP
;   06 OR      16 OR      26 AND     36 AND     46 EOR     56 EOR     66 CMP     76 CMP
;   07 OR      17 OR      27 AND     37 AND     47 EOR     57 EOR     67 CMP     77 CMP
;   08 OR      18 OR      28 AND     38 AND     48 EOR     58 EOR     68 CMP     78 CMP
;   09 OR      19 OR      29 AND     39 AND     49 EOR     59 EOR     69 CMP     79 CMP
;   0A OR1     1A DECW    2A OR1     3A INCW    4A AND1    5A CMPW    6A AND1    7A ADDW
;   0B ASL     1B ASL     2B ROL     3B ROL     4B LSR     5B LSR     6B ROR     7B ROR
;   0C ASL     1C ASL     2C ROL     3C ROL     4C LSR     5C LSR     6C ROR     7C ROR
;   0D PUSH    1D DEC     2D PUSH    3D INC     4D PUSH    5D MOV     6D PUSH    7D MOV
;   0E TSET1   1E CMP     2E CBNE    3E CMP     4E TCLR1   5E CMP     6E DBNZ    7E CMP
;   0F BRK     1F JMP     2F BRA     3F CALL    4F PCALL   5F JMP     6F RET     7F RETI
;
;   80 SETC    90 BCC     A0 EI      B0 BCS     C0 DI      D0 BNE     E0 CLRV    F0 BEQ
;   81 TCALL   91 TCALL   A1 TCALL   B1 TCALL   C1 TCALL   D1 TCALL   E1 TCALL   F1 TCALL
;   82 SET1    92 CLR1    A2 SET1    B2 CLR1    C2 SET1    D2 CLR1    E2 SET1    F2 CLR1
;   83 BBS     93 BBC     A3 BBS     B3 BBC     C3 BBS     D3 BBC     E3 BBS     F3 BBC
;   84 ADC     94 ADC     A4 SBC     B4 SBC     C4 MOV     D4 MOV     E4 MOV     F4 MOV
;   85 ADC     95 ADC     A5 SBC     B5 SBC     C5 MOV     D5 MOV     E5 MOV     F5 MOV
;   86 ADC     96 ADC     A6 SBC     B6 SBC     C6 MOV     D6 MOV     E6 MOV     F6 MOV
;   87 ADC     97 ADC     A7 SBC     B7 SBC     C7 MOV     D7 MOV     E7 MOV     F7 MOV
;   88 ADC     98 ADC     A8 SBC     B8 SBC     C8 CMP     D8 MOV     E8 MOV     F8 MOV
;   89 ADC     99 ADC     A9 SBC     B9 SBC     C9 MOV     D9 MOV     E9 MOV     F9 MOV
;   8A EOR1    9A SUBW    AA MOV1    BA MOVW    CA MOV1    DA MOVW    EA NOT1    FA MOV
;   8B DEC     9B DEC     AB INC     BB INC     CB MOV     DB MOV     EB MOV     FB MOV
;   8C DEC     9C DEC     AC INC     BC INC     CC MOV     DC DEC     EC MOV     FC INC
;   8D MOV     9D MOV     AD CMP     BD MOV     CD MOV     DD MOV     ED NOTC    FD MOV
;   8E POP     9E DIV     AE POP     BE DAS     CE POP     DE CBNE    EE POP     FE DBNZ
;   8F MOV     9F XCN     AF MOV     BF MOV     CF MUL     DF DAA     EF SLEEP   FF STOP


;===================================================================================================
;NOP - No Operation
; N V P B H I Z C
;
;NOp
%macro Opc00 0
    CleanUp 2,1                                                                 ;Do nothing
%endmacro


;===================================================================================================
;ADC - Add with Carry
; N V P B H I Z C
; * *     *   * *
;AdC A,#imm
%macro Opc88 0
    ShR     byte [PSW+CF],1
    AdC     A,[OP1]
    CleanUp 2,2,na,NVHZC
%endmacro

;AdC A,dp
%macro Opc84 0
    Ldp
    CheckIO RD
    ShR     byte [PSW+CF],1
    AdC     A,[DPI]
    CleanUp 3,2,RD,NVHZC
%endmacro

;AdC A,dp+X
%macro Opc94 0
    LdpX
    CheckIO RD
    ShR     byte [PSW+CF],1
    AdC     A,[DPI]
    CleanUp 4,2,RD,NVHZC
%endmacro

;AdC A,abs
%macro Opc85 0
    Labs
    CheckIO RA
    ShR     byte [PSW+CF],1
    AdC     A,[ABSL]
    CleanUp 4,3,RA,NVHZC
%endmacro

;AdC A,abs+X
%macro Opc95 0
    LabsX
    CheckIO RA
    ShR     byte [PSW+CF],1
    AdC     A,[ABSL]
    CleanUp 5,3,RA,NVHZC
%endmacro

;AdC A,abs+Y
%macro Opc96 0
    LabsY
    CheckIO RA
    ShR     byte [PSW+CF],1
    AdC     A,[ABSL]
    CleanUp 5,3,RA,NVHZC
%endmacro

;AdC A,(X)
%macro Opc86 0
    LX
    CheckIO RD
    ShR     byte [PSW+CF],1
    AdC     A,[DPI]
    CleanUp 3,1,RD,NVHZC
%endmacro

;AdC A,[dp+X]
%macro Opc87 0
    LadpX
    CheckIO RA
    ShR     byte [PSW+CF],1
    AdC     A,[ABSL]
    CleanUp 6,2,RA,NVHZC
%endmacro

;AdC A,[dp]+Y
%macro Opc97 0
    LadpY
    CheckIO RA
    ShR     byte [PSW+CF],1
    AdC     A,[ABSL]
    CleanUp 6,2,RA,NVHZC
%endmacro

;AdC dp,#imm
%macro Opc98 0
    Mov     DH,[OP1]
    Ldp2
    CheckIO RD
    CheckIO WD
    ShR     byte [PSW+CF],1
    AdC     [DPI],DH
    CleanUp 5,3,WD,NVHZC
%endmacro

;AdC dp,dp
%macro Opc89 0
    Ldp
    CheckIO RD
    Mov     DH,[DPI]
    RdPost  0
    Ldp2
    CheckIO RD
    CheckIO WD
    ShR     byte [PSW+CF],1
    AdC     [DPI],DH
    CleanUp 6,3,WD,NVHZC
%endmacro

;AdC (X),(Y)
%macro Opc99 0
    LY
    CheckIO RD
    Mov     DH,[DPI]
    RdPost  0
    LX
    CheckIO RD
    CheckIO WD
    ShR     byte [PSW+CF],1
    AdC     [DPI],DH
    CleanUp 5,1,WD,NVHZC
%endmacro


;===================================================================================================
;ADDW - Add Word
; N V P B H I Z C
; * *     *   * *
;AddW YA,dp
%macro Opc7A 0
    Ldp
    CheckIO RD16
    Mov     DL,[DPI]
    Inc     BL
    Mov     DH,[DPI]
    Dec     BL
%if HALFC
    Mov     CL,Y                                                                ;H is the carry out of bit 11, not x86 AF (out of bit 3)
    XOr     CL,DH                                                               ;CL = Y ^ high byte of dp
    Add     YA,DX
    GetNVZC                                                                     ;Capture the flags before XOr/Test overwrite them
    XOr     CL,Y                                                                ;Bit 4 of (Y ^ dp ^ sum) is the carry out of bit 11
    Test    CL,10h
    SetNZ   [PSW+H]
    CleanUp 5,2,RD16
%else
    Add     YA,DX
    CleanUp 5,2,RD16,NVZC
%endif
%endmacro


;===================================================================================================
;AND - Bit-wise Logical And
; N V P B H I Z C
; *           *
;And A,#imm
%macro Opc28 0
    And     A,[OP1]
    CleanUp 2,2,na,NZ
%endmacro

;And A,dp
%macro Opc24 0
    Ldp
    CheckIO RD
    And     A,[DPI]
    CleanUp 3,2,RD,NZ
%endmacro

;And A,dp+X
%macro Opc34 0
    LdpX
    CheckIO RD
    And     A,[DPI]
    CleanUp 4,2,RD,NZ
%endmacro

;And A,abs
%macro Opc25 0
    Labs
    CheckIO RA
    And     A,[ABSL]
    CleanUp 4,3,RA,NZ
%endmacro

;And A,abs+X
%macro Opc35 0
    LabsX
    CheckIO RA
    And     A,[ABSL]
    CleanUp 5,3,RA,NZ
%endmacro

;And A,abs+Y
%macro Opc36 0
    LabsY
    CheckIO RA
    And     A,[ABSL]
    CleanUp 5,3,RA,NZ
%endmacro

;And A,(X)
%macro Opc26 0
    LX
    CheckIO RD
    And     A,[DPI]
    CleanUp 3,1,RD,NZ
%endmacro

;And A,[dp+X]
%macro Opc27 0
    LadpX
    CheckIO RA
    And     A,[ABSL]
    CleanUp 6,2,RA,NZ
%endmacro

;And A,[dp]+Y
%macro Opc37 0
    LadpY
    CheckIO RA
    And     A,[ABSL]
    CleanUp 6,2,RA,NZ
%endmacro

;And dp,#imm
%macro Opc38 0
    Ldp2
    CheckIO RD
    CheckIO WD
    Mov     DH,[OP1]
    And     [DPI],DH
    CleanUp 5,3,WD,NZ
%endmacro

;And dp,dp
%macro Opc29 0
    Ldp
    CheckIO RD
    Mov     DH,[DPI]
    RdPost  0
    Ldp2
    CheckIO RD
    CheckIO WD
    And     [DPI],DH
    CleanUp 6,3,WD,NZ
%endmacro

;And (X),(Y)
%macro Opc39 0
    LY
    CheckIO RD
    Mov     DH,[DPI]
    RdPost  0
    LX
    CheckIO RD
    CheckIO WD
    And     [DPI],DH
    CleanUp 5,1,WD,NZ
%endmacro


;===================================================================================================
;AND1 - And Carry with Absolute Bit
; N V P B H I Z C
;               *
;And1 C,mem.bit
%macro Opc4A 0
    Lmbit                                                                       ;The byte is always read, even when C is zero
    CheckIO RA
    Cmp     byte [PSW+CF],0                                                     ;Is carry zero?
    JZ      %%Nc                                                                ;   Yes, result will be zero anyway
        Mov     CL,[ABSL]                                                       ;CL, not BL, so BX keeps the address for RdPost
        BT      ECX,EDX                                                         ;(Bit Test only uses the first five bits of EDX)
        CleanUp 4,3,RA,C

    %%Nc:
    CleanUp 4,3,RA
%endmacro

;And1 C,/mem.bit
%macro Opc6A 0
    Lmbit
    CheckIO RA
    Cmp     byte [PSW+CF],0
    JZ      %%Ncn
        Mov     CL,[ABSL]
        BT      ECX,EDX
        CleanUp 4,3,RA,Cs

    %%Ncn:
    CleanUp 4,3,RA
%endmacro


;===================================================================================================
;ASL - Arithmetic Shift Left
; N V P B H I Z C
; *           * *
;ASL A
%macro Opc1C 0
    ShL     A,1
    CleanUp 2,1,na,NZC
%endmacro

;ASL dp
%macro Opc0B 0
    Ldp
    CheckIO RD
    CheckIO WD
    ShL     byte [DPI],1
    CleanUp 4,2,WD,NZC
%endmacro

;ASL dp+X
%macro Opc1B 0
    LdpX
    CheckIO RD
    CheckIO WD
    ShL     byte [DPI],1
    CleanUp 5,2,WD,NZC
%endmacro

;ASL abs
%macro Opc0C 0
    Labs
    CheckIO RA
    CheckIO WA
    ShL     byte [ABSL],1
    CleanUp 5,3,WA,NZC
%endmacro


;===================================================================================================
;BBC - Branch If Bit Clear
; N V P B H I Z C

    ;-----------------------------------------
    ;Branch if bit clear
    ;   %1 - Bit to test (0-7)

    %macro BBC 1
        Ldp                                                                     ;Load DP pointer
        CheckIO RD
        Test    byte [DPI],1 << %1                                              ;Test requested bit, is it clear?
        JNZ     %%BCDone                                                        ;   No, clean up
            LOP2
            MovSX   EDX,byte [OP2]                                              ;EDX = Relative adjustment
            Add     PC,DX                                                       ;Adjust PC
            CleanUp 7,3,RD

        %%BCDone:
        CleanUp 5,3,RD
    %endmacro

;BBC dp.0,rel
%macro Opc13 0
    BBC     0
%endmacro

;BBC dp.1,rel
%macro Opc33 0
    BBC     1
%endmacro

;BBC dp.2,rel
%macro Opc53 0
    BBC     2
%endmacro

;BBC dp.3,rel
%macro Opc73 0
    BBC     3
%endmacro

;BBC dp.4,rel
%macro Opc93 0
    BBC     4
%endmacro

;BBC dp.5,rel
%macro OpcB3 0
    BBC     5
%endmacro

;BBC dp.6,rel
%macro OpcD3 0
    BBC     6
%endmacro

;BBC dp.7,rel
%macro OpcF3 0
    BBC     7
%endmacro


;===================================================================================================
;BBS - Branch If Bit Set
; N V P B H I Z C

    ;-----------------------------------------
    ;Branch if bit set
    ;   %1 - Bit to test (0-7)

    %macro BBS 1
        Ldp
        CheckIO RD
        Test    byte [DPI],1 << %1                                              ;Test the requested bit, is it set?
        JZ      %%BSDone                                                        ;   No, clean up
            LOP2
            MovSX   EDX,byte [OP2]                                              ;DX = Relative adjustment
            Add     PC,DX                                                       ;Add relative displacement to PC
            CleanUp 7,3,RD

        %%BSDone:
        CleanUp 5,3,RD
    %endmacro

;BBS dp.0,rel
%macro Opc03 0
    BBS     0
%endmacro

;BBS dp.1,rel
%macro Opc23 0
    BBS     1
%endmacro

;BBS dp.2,rel
%macro Opc43 0
    BBS     2
%endmacro

;BBS dp.3,rel
%macro Opc63 0
    BBS     3
%endmacro

;BBS dp.4,rel
%macro Opc83 0
    BBS     4
%endmacro

;BBS dp.5,rel
%macro OpcA3 0
    BBS     5
%endmacro

;BBS dp.6,rel
%macro OpcC3 0
    BBS     6
%endmacro

;BBS dp.7,rel
%macro OpcE3 0
    BBS     7
%endmacro


;===================================================================================================
;Bxx - Conditional Branch
; N V P B H I Z C

    ;-----------------------------------------
    ;Branch on condition
    ;   %1 - Flag to Test
    ;   %2 - Condition of flag (0 or 1)

    %macro Bxx 2
        Test    byte [PSW+%1],1

        %if %2 == 1
            JZ      %%BxDone
        %else
            JNZ     %%BxDone
        %endif

            MovSX   EBX,byte [OP1]
            Add     PC,BX
            CleanUp 4,2

        %%BxDone:
        CleanUp 2,2
    %endmacro

;BCC rel - Branch if Carry Clear (JAE)
%macro Opc90 0
    Bxx     CF,0
%endmacro

;BCS rel - Branch if Carry Set (JB)
%macro OpcB0 0
    Bxx     CF,1
%endmacro

;BNE rel - Branch if Not Equal (JNE/JNZ)
%macro OpcD0 0
    Bxx     Z,0
%endmacro

;BEQ rel - Branch if Equal (JE/JZ)
%macro OpcF0 0
    Bxx     Z,1
%endmacro

;BVC rel - Branch if Overflow Clear (JNO)
%macro Opc50 0
    Bxx     V,0
%endmacro

;BVS rel - Branch if Overflow Set (JO)
%macro Opc70 0
    Bxx     V,1
%endmacro

;BPL rel - Branch if Plus (JNS)
%macro Opc10 0
    Bxx     N,0
%endmacro

;BMI rel - Branch if Minus (JS)
%macro Opc30 0
    Bxx     N,1
%endmacro


;===================================================================================================
;BRA - Branch (JMP Short)
; N V P B H I Z C
;
;BRA rel
%macro Opc2F 0
    MovSX   EBX,byte [OP1]
    Add     PC,BX
    CleanUp 4,2
%endmacro


;===================================================================================================
;BRK - Software Interrupt
; N V P B H I Z C
;       1   0
;Brk
%macro Opc0F 0
    PushW   PC
    CmpPSW
    PushB   PS
    Mov     PC,[0FFDEh+RAM]
    Mov     byte [PSW+B],1
    Mov     byte [PSW+I],0
    CleanUp 8,1
%endmacro


;===================================================================================================
;CALL - Call Procedure
; N V P B H I Z C
;
;Call abs
%macro Opc3F 0
    LRAM                                                                        ;Refresh the $10000 copy in case the operand wraps
    Mov     DX,[OP1]                                                            ;Read the target before pushing, as the hardware
    Push    PDX                                                                 ; does, so a push onto the operand cannot change it
    Add     PC,2
    PushW   PC
    Mov     BX,[PSP]                                                            ;BX = Target, as in JMP abs (PBX still points into
    CheckIO RA                                                                  ; RAM after PushW, so only BX needs replacing)
    Pop     PDX
    Mov     PC,DX
    CleanUp 8,na
%endmacro


;===================================================================================================
;CBNE - Compare with A, Branch if Not Equal
; N V P B H I Z C
;
;CBNE dp,rel
%macro Opc2E 0
    Ldp
    CheckIO RD
    Cmp     A,[DPI]
    JE      %%NCBdp
        LOP2
        MovSX   EDX,byte [OP2]
        Add     PC,DX
        CleanUp 7,3,RD

    %%NCBdp:
    CleanUp 5,3,RD
%endmacro

;CBNE dp+X,rel
%macro OpcDE 0
    LdpX
    CheckIO RD
    Cmp     A,[DPI]
    JE      %%NCBdpx
        LOP2
        MovSX   EDX,byte [OP2]
        Add     PC,DX
        CleanUp 8,3,RD

    %%NCBdpx:
    CleanUp 6,3,RD
%endmacro


;===================================================================================================
;CLR1 - Clear Bit
; N V P B H I Z C

    ;-----------------------------------------
    ;Clear bit
    ;   %1 - Bit to clear (0-7)

    %macro Clr 1
        Ldp
        CheckIO RD
        CheckIO WD
        And     byte [DPI],~(1 << %1)
        CleanUp 4,2,WD
    %endmacro

;Clr1 dp.0
%macro Opc12 0
    Clr     0
%endmacro

;Clr1 dp.1
%macro Opc32 0
    Clr     1
%endmacro

;Clr1 dp.2
%macro Opc52 0
    Clr     2
%endmacro

;Clr1 dp.3
%macro Opc72 0
    Clr     3
%endmacro

;Clr1 dp.4
%macro Opc92 0
    Clr     4
%endmacro

;Clr1 dp.5
%macro OpcB2 0
    Clr     5
%endmacro

;Clr1 dp.6
%macro OpcD2 0
    Clr     6
%endmacro

;Clr1 dp.7
%macro OpcF2 0
    Clr     7
%endmacro


;===================================================================================================
;CLRC - Clear Carry Flag
; N V P B H I Z C
;               0
;ClrC
%macro Opc60 0
    Mov     byte [PSW+CF],0
    CleanUp 2,1
%endmacro


;===================================================================================================
;CLRP - Clear Direct Page Flag
; N V P B H I Z C
;     0
;ClrP
%macro Opc20 0
    Mov     byte [PSW+P],0
    CleanUp 2,1
%endmacro


;===================================================================================================
;CLRV - Clear Overflow and Half-carry Flags
; N V P B H I Z C
;   0     0
;ClrV
%macro OpcE0 0
    Mov     byte [PSW+V],0
    Mov     byte [PSW+H],0
    CleanUp 2,1
%endmacro


;===================================================================================================
;CMP - Compare Two Operands
; N V P B H I Z C
; *           * *
;Cmp A,#imm
%macro Opc68 0
    Cmp     A,[OP1]
    CleanUp 2,2,na,NZCs
%endmacro

;Cmp X,#imm
%macro OpcC8 0
    Cmp     X,[OP1]
    CleanUp 2,2,na,NZCs
%endmacro

;Cmp Y,#imm
%macro OpcAD 0
    Cmp     Y,[OP1]
    CleanUp 2,2,na,NZCs
%endmacro

;Cmp A,dp
%macro Opc64 0
    Ldp
    CheckIO RD
    Cmp     A,[DPI]
    CleanUp 3,2,RD,NZCs
%endmacro

;Cmp X,dp
%macro Opc3E 0
    Ldp
    CheckIO RD
    Cmp     X,[DPI]
    CleanUp 3,2,RD,NZCs
%endmacro

;Cmp Y,dp
%macro Opc7E 0
    Ldp
    CheckIO RD
    Cmp     Y,[DPI]
    CleanUp 3,2,RD,NZCs
%endmacro

;Cmp A,dp+X
%macro Opc74 0
    LdpX
    CheckIO RD
    Cmp     A,[DPI]
    CleanUp 4,2,RD,NZCs
%endmacro

;Cmp A,abs
%macro Opc65 0
    Labs
    CheckIO RA
    Cmp     A,[ABSL]
    CleanUp 4,3,RA,NZCs
%endmacro

;Cmp X,abs
%macro Opc1E 0
    Labs
    CheckIO RA
    Cmp     X,[ABSL]
    CleanUp 4,3,RA,NZCs
%endmacro

;Cmp Y,abs
%macro Opc5E 0
    Labs
    CheckIO RA
    Cmp     Y,[ABSL]
    CleanUp 4,3,RA,NZCs
%endmacro

;Cmp A,abs+X
%macro Opc75 0
    LabsX
    CheckIO RA
    Cmp     A,[ABSL]
    CleanUp 5,3,RA,NZCs
%endmacro

;Cmp A,abs+Y
%macro Opc76 0
    LabsY
    CheckIO RA
    Cmp     A,[ABSL]
    CleanUp 5,3,RA,NZCs
%endmacro

;Cmp A,(X)
%macro Opc66 0
    LX
    CheckIO RD
    Cmp     A,[DPI]
    CleanUp 3,1,RD,NZCs
%endmacro

;Cmp A,[dp+X]
%macro Opc67 0
    LadpX
    CheckIO RA
    Cmp     A,[ABSL]
    CleanUp 6,2,RA,NZCs
%endmacro

;Cmp A,[dp]+Y
%macro Opc77 0
    LadpY
    CheckIO RA
    Cmp     A,[ABSL]
    CleanUp 6,2,RA,NZCs
%endmacro

;Cmp dp,#imm
%macro Opc78 0
    Ldp2
    CheckIO RD
    Mov     DH,[OP1]
    Cmp     [DPI],DH
    CleanUp 5,3,RD,NZCs
%endmacro

;Cmp dp,dp
%macro Opc69 0
    Ldp
    CheckIO RD
    Mov     DH,[DPI]
    RdPost  0
    Ldp2
    CheckIO RD
    Cmp     [DPI],DH
    CleanUp 6,3,RD,NZCs
%endmacro

;Cmp (X),(Y)
%macro Opc79 0
    LY
    CheckIO RD
    Mov     DH,[DPI]
    RdPost  0
    LX
    CheckIO RD
    Cmp     [DPI],DH
    CleanUp 5,1,RD,NZCs
%endmacro


;===================================================================================================
;CMPW - Compare Two Words
; N V P B H I Z C
; *           * *
;CmpW YA,dp
%macro Opc5A 0
    Ldp
    CheckIO RD16
    Mov     DL,[DPI]
    Inc     BL
    Mov     DH,[DPI]
    Dec     BL
    Cmp     YA,DX
    CleanUp 4,2,RD16,NZCs
%endmacro


;===================================================================================================
;DAA - Decimal Adjust After Addition
; N V P B H I Z C
; *           * *
;DAA A
;   The hardware algorithm, applied to the PSW flags directly.  The x86 'DAA' instruction is not
;   used, since it is not encodable in 64-bit mode.
%macro OpcDF 0
    Test    byte [PSW+CF],-1                                                    ;If C or A > 99h, add 60h and set C
    JNZ     %%Hi
    Cmp     A,99h
    JBE     %%Lo
    %%Hi:
        Add     A,60h
        Mov     byte [PSW+CF],1

    %%Lo:
    Test    byte [PSW+H],-1                                                     ;If H or the low nibble > 9, add 6
    JNZ     %%Adj
    Mov     DL,A
    And     DL,0Fh
    Cmp     DL,9
    JBE     %%Done
    %%Adj:
        Add     A,6

    %%Done:
    Test    A,A
    CleanUp 3,1,na,NZ
%endmacro


;===================================================================================================
;DAS - Decimal Adjust After Subtraction
; N V P B H I Z C
; *           * *
;DAS A
;   The hardware algorithm, applied to the PSW flags directly.  Unlike the x86 'DAS' instruction, a
;   borrow from the low nibble adjustment does not change C.
%macro OpcBE 0
    Test    byte [PSW+CF],-1                                                    ;If not C or A > 99h, subtract 60h and clear C
    JZ      %%Hi
    Cmp     A,99h
    JBE     %%Lo
    %%Hi:
        Sub     A,60h
        Mov     byte [PSW+CF],0

    %%Lo:
    Test    byte [PSW+H],-1                                                     ;If not H or the low nibble > 9, subtract 6
    JZ      %%Adj
    Mov     DL,A
    And     DL,0Fh
    Cmp     DL,9
    JBE     %%Done
    %%Adj:
        Sub     A,6

    %%Done:
    Test    A,A
    CleanUp 3,1,na,NZ
%endmacro


;===================================================================================================
;DBNZ - Decrease byte, Branch if not Zero
; N V P B H I Z C
;
;DBNZ Y,rel
%macro OpcFE 0
    Dec     Y
    JZ      %%NDBy
        MovSX   EBX,byte [OP1]
        Add     PC,BX
        CleanUp 6,2

    %%NDBy:
    CleanUp 4,2
%endmacro

;DBNZ dp,rel
%macro Opc6E 0
    Ldp
    CheckIO RD
    CheckIO WD
    Dec     byte [DPI]
    JZ      %%NDBdp
        LOP2
        MovSX   EDX,byte [OP2]
        Add     PC,DX
        CleanUp 7,3,WD

    %%NDBdp:
    CleanUp 5,3,WD
%endmacro


;===================================================================================================
;DEC - Decrease Byte by 1
; N V P B H I Z C
; *           *
;Dec A
%macro Opc9C 0
    Dec     A
    CleanUp 2,1,na,NZ
%endmacro

;Dec X
%macro Opc1D 0
    Dec     X
    CleanUp 2,1,na,NZ
%endmacro

;Dec Y
%macro OpcDC 0
    Dec     Y
    CleanUp 2,1,na,NZ
%endmacro

;Dec dp
%macro Opc8B 0
    Ldp
    CheckIO RD
    CheckIO WD
    Dec     byte [DPI]
    CleanUp 4,2,WD,NZ
%endmacro

;Dec dp+X
%macro Opc9B 0
    LdpX
    CheckIO RD
    CheckIO WD
    Dec     byte [DPI]
    CleanUp 5,2,WD,NZ
%endmacro

;Dec abs
%macro Opc8C 0
    Labs
    CheckIO RA
    CheckIO WA
    Dec     byte [ABSL]
    CleanUp 5,3,WA,NZ
%endmacro


;===================================================================================================
;DECW - Decrease Word by 1
; N V P B H I Z C
; *           *
;DecW dp
%macro Opc1A 0
    Ldp
    CheckIO RD16
    CheckIO WD16
    Mov     DL,[DPI]
    Inc     BL
    Mov     DH,[DPI]
    Dec     DX
    Mov     [DPI],DH
    Dec     BL
    Mov     [DPI],DL
    Test    DX,DX
    CleanUp 6,2,WD16,NZ
%endmacro


;===================================================================================================
;DI - Disable Interrupts
; N V P B H I Z C
;           0
;DI
%macro OpcC0 0
    Mov     byte [PSW+I],0
    CleanUp 3,1
%endmacro


;===================================================================================================
;DIV - Divide
; N V P B H I Z C
; * *     *   *
;Div YA,X
%macro Opc9E 0
    MovZX   EDX,Y                                                               ;EDX = Y
    MovZX   EBX,X                                                               ;EBX = X
    Cmp     DL,BL
    SetAE   [PSW+V]

%if HALFC
    And     DL,0Fh
    And     BL,0Fh
    Cmp     DL,BL
    SetAE   [PSW+H]

    Mov     DL,Y
    Mov     BL,X
%endif

    Test    BL,BL
    JZ      %%Div0

    Add     BX,BX                                                               ;BX = X << 1
    Cmp     DX,BX
    JAE     %%DivOF
        XOr     DX,DX                                                           ;DX:AX = YA
        MovZX   BX,X                                                            ;BX = X

        Div     BX                                                              ;A = AL
        Mov     Y,DL                                                            ;Y = DL
        Test    A,A
        CleanUp 12,1,na,NZ

    %%Div0:
        RoL     YA,8
        Not     A
        Mov     byte [PSW+V],1
        Test    A,A
        CleanUp 12,1,na,NZ

    %%DivOF:
        XOr     DX,DX                                                           ;DX:AX = YA - X << 9
        MovZX   BX,X
        ShL     BX,9
        Sub     AX,BX

        MovZX   BX,X                                                            ;BX = 256 - X
        Not     BL
        Inc     BX

        Div     BX
        Not     A                                                               ;A = 255 - AL
        Add     DL,X                                                            ;Y = X + DL
        Mov     Y,DL
        Test    A,A
        CleanUp 12,1,na,NZ
%endmacro


;===================================================================================================
;EI - Enable Interrupts
; N V P B H I Z C
;           1
;EI
%macro OpcA0 0
    Mov     byte [PSW+I],1
    CleanUp 3,1
%endmacro


;===================================================================================================
;EOR - Bit-wise Logical Exclusive Or
; N V P B H I Z C
; *           *
;EOr A,#imm
%macro Opc48 0
    XOr     A,[OP1]
    CleanUp 2,2,na,NZ
%endmacro

;EOr A,dp
%macro Opc44 0
    Ldp
    CheckIO RD
    XOr     A,[DPI]
    CleanUp 3,2,RD,NZ
%endmacro

;EOr A,dp+X
%macro Opc54 0
    LdpX
    CheckIO RD
    XOr     A,[DPI]
    CleanUp 4,2,RD,NZ
%endmacro

;EOr A,abs
%macro Opc45 0
    Labs
    CheckIO RA
    XOr     A,[ABSL]
    CleanUp 4,3,RA,NZ
%endmacro

;EOr A,abs+X
%macro Opc55 0
    LabsX
    CheckIO RA
    XOr     A,[ABSL]
    CleanUp 5,3,RA,NZ
%endmacro

;EOr A,abs+Y
%macro Opc56 0
    LabsY
    CheckIO RA
    XOr     A,[ABSL]
    CleanUp 5,3,RA,NZ
%endmacro

;EOr A,(X)
%macro Opc46 0
    LX
    CheckIO RD
    XOr     A,[DPI]
    CleanUp 3,1,RD,NZ
%endmacro

;EOr A,[dp+X]
%macro Opc47 0
    LadpX
    CheckIO RA
    XOr     A,[ABSL]
    CleanUp 6,2,RA,NZ
%endmacro

;EOr A,[dp]+Y
%macro Opc57 0
    LadpY
    CheckIO RA
    XOr     A,[ABSL]
    CleanUp 6,2,RA,NZ
%endmacro

;EOr dp,#imm
%macro Opc58 0
    Ldp2
    CheckIO RD
    CheckIO WD
    Mov     DH,[OP1]
    XOr     [DPI],DH
    CleanUp 5,3,WD,NZ
%endmacro

;EOr dp,dp
%macro Opc49 0
    Ldp
    CheckIO RD
    Mov     DH,[DPI]
    RdPost  0
    Ldp2
    CheckIO RD
    CheckIO WD
    XOr     [DPI],DH
    CleanUp 6,3,WD,NZ
%endmacro

;EOr (X),(Y)
%macro Opc59 0
    LY
    CheckIO RD
    Mov     DH,[DPI]
    RdPost  0
    LX
    CheckIO RD
    CheckIO WD
    XOr     [DPI],DH
    CleanUp 5,1,WD,NZ
%endmacro


;===================================================================================================
;EOR1 - XOr Carry with Absolute Bit
; N V P B H I Z C
;               *
;EOr1 C,mem.bit
%macro Opc8A 0
    Lmbit
    CheckIO RA
    Mov     CL,[ABSL]
    BT      ECX,EDX
    AdC     byte [PSW+CF],0
    And     byte [PSW+CF],1
    CleanUp 5,3,RA
%endmacro


;===================================================================================================
;INC - Increase Byte by 1
; N V P B H I Z C
; *           *
;Inc A
%macro OpcBC 0
    Inc     A
    CleanUp 2,1,na,NZ
%endmacro

;Inc X
%macro Opc3D 0
    Inc     X
    CleanUp 2,1,na,NZ
%endmacro

;Inc Y
%macro OpcFC 0
    Inc     Y
    CleanUp 2,1,na,NZ
%endmacro

;Inc dp
%macro OpcAB 0
    Ldp
    CheckIO RD
    CheckIO WD
    Inc     byte [DPI]
    CleanUp 4,2,WD,NZ
%endmacro

;Inc dp+X
%macro OpcBB 0
    LdpX
    CheckIO RD
    CheckIO WD
    Inc     byte [DPI]
    CleanUp 5,2,WD,NZ
%endmacro

;Inc abs
%macro OpcAC 0
    Labs
    CheckIO RA
    CheckIO WA
    Inc     byte [ABSL]
    CleanUp 5,3,WA,NZ
%endmacro


;===================================================================================================
;INCW - Increase Word by 1
; N V P B H I Z C
; *           *
;IncW dp
%macro Opc3A 0
    Ldp
    CheckIO RD16
    CheckIO WD16
    Mov     DL,[DPI]
    Inc     BL
    Mov     DH,[DPI]
    Inc     DX
    Mov     [DPI],DH
    Dec     BL
    Mov     [DPI],DL
    Test    DX,DX
    CleanUp 6,2,WD16,NZ
%endmacro


;===================================================================================================
;JMP - Indirect Jump
; N V P B H I Z C
;
;Jmp abs
%macro Opc5F 0
    LRAM
    Mov     BX,[OP1]
    CheckIO RA
    Mov     PC,[OP1]
    CleanUp 3,na
%endmacro

;Jmp [abs+X]
%macro Opc1F 0
    LaabsX
    Cmp     BX,0FCh                                                             ;Does the pointer touch a counter ($00FC-$00FF)?
    JB      %%Read                                                              ;   No
    Cmp     BX,0FFh
    JA      %%Read                                                              ;   No
        Mov     CL,[ABSL+1]                                                     ;CL = High byte
        Cmp     BL,0FEh                                                         ;Is it a counter ($00FD-$00FF)?
        JA      %%NoHigh                                                        ;   No ($0100 when the pointer is at $00FF)
            Mov     byte [ABSL+1],0                                             ;   Yes, reading it clears it

        %%NoHigh:
        Cmp     BL,0FDh                                                         ;Is the low byte a counter?
        JB      %%LowFC                                                         ;   No
            XChg    BH,[ABSL]                                                   ;   Yes, BH = Low byte and the counter is cleared, as BH
            Mov     BL,BH                                                       ;    was 0 in page 0
            Jmp     %%High

        %%LowFC:
        Mov     BL,[ABSL]

        %%High:
        Mov     BH,CL
        Jmp     %%Target

    %%Read:
    Mov     BX,[ABSL]                                                           ;BX = Jump target

    %%Target:
    CheckIO RA                                                                  ;The pointer read only forms the address, so the target is
                                                                                ; checked instead, as in 'JMP !a'
    Mov     PC,BX
    CleanUp 6,na
%endmacro


;===================================================================================================
;LSR - Logical Shift Right
; N V P B H I Z C
; *           * *
;LSR A
%macro Opc5C 0
    ShR     A,1
    CleanUp 2,1,na,NZC
%endmacro

;LSR dp
%macro Opc4B 0
    Ldp
    CheckIO RD
    CheckIO WD
    ShR     byte [DPI],1
    CleanUp 4,2,WD,NZC
%endmacro

;LSR dp+X
%macro Opc5B 0
    LdpX
    CheckIO RD
    CheckIO WD
    ShR     byte [DPI],1
    CleanUp 5,2,WD,NZC
%endmacro

;LSR abs
%macro Opc4C 0
    Labs
    CheckIO RA
    CheckIO WA
    ShR     byte [ABSL],1
    CleanUp 5,3,WA,NZC
%endmacro


;===================================================================================================
;MOV - Load Immediate
; N V P B H I Z C
; *           *
;Mov A,#imm
%macro OpcE8 0
    Mov     A,[OP1]
    Test    A,A
    CleanUp 2,2,na,NZ
%endmacro

;Mov X,#imm
%macro OpcCD 0
    Mov     X,[OP1]
    Test    X,X
    CleanUp 2,2,na,NZ
%endmacro

;Mov Y,#imm
%macro Opc8D 0
    Mov     Y,[OP1]
    Test    Y,Y
    CleanUp 2,2,na,NZ
%endmacro


;===================================================================================================
;MOV - Copy Register
; N V P B H I Z C
; *           *
;Mov A,X
%macro Opc7D 0
    Mov     A,X
    Test    A,A
    CleanUp 2,1,na,NZ
%endmacro

;Mov A,Y
%macro OpcDD 0
    Mov     A,Y
    Test    A,A
    CleanUp 2,1,na,NZ
%endmacro

;Mov X,A
%macro Opc5D 0
    Mov     X,A
    Test    X,X
    CleanUp 2,1,na,NZ
%endmacro

;Mov Y,A
%macro OpcFD 0
    Mov     Y,A
    Test    Y,Y
    CleanUp 2,1,na,NZ
%endmacro

;Mov X,SP
%macro Opc9D 0
    Mov     X,byte [regSP]
    Test    X,X
    CleanUp 2,1,na,NZ
%endmacro

;Mov SP,X (flags not affected)
%macro OpcBD 0
    Mov     byte [regSP],X
    CleanUp 2,1
%endmacro


;===================================================================================================
;MOV - Load Memory Into Register
; N V P B H I Z C
; *           *
;Mov A,dp
%macro OpcE4 0
    Ldp
    CheckIO RD
    Mov     A,[DPI]
    Test    A,A
    CleanUp 3,2,RD,NZ
%endmacro

;Mov X,dp
%macro OpcF8 0
    Ldp
    CheckIO RD
    Mov     X,[DPI]
    Test    X,X
    CleanUp 3,2,RD,NZ
%endmacro

;Mov Y,dp
%macro OpcEB 0
    Ldp
    CheckIO RD
    Mov     Y,[DPI]
    Test    Y,Y
    CleanUp 3,2,RD,NZ
%endmacro

;Mov A,dp+X
%macro OpcF4 0
    LdpX
    CheckIO RD
    Mov     A,[DPI]
    Test    A,A
    CleanUp 4,2,RD,NZ
%endmacro

;Mov X,dp+Y
%macro OpcF9 0
    LdpY
    CheckIO RD
    Mov     X,[DPI]
    Test    X,X
    CleanUp 4,2,RD,NZ
%endmacro

;Mov Y,dp+X
%macro OpcFB 0
    LdpX
    CheckIO RD
    Mov     Y,[DPI]
    Test    Y,Y
    CleanUp 4,2,RD,NZ
%endmacro

;Mov A,abs
%macro OpcE5 0
    Labs
    CheckIO RA
    Mov     A,[ABSL]
    Test    A,A
    CleanUp 4,3,RA,NZ
%endmacro

;Mov X,abs
%macro OpcE9 0
    Labs
    CheckIO RA
    Mov     X,[ABSL]
    Test    X,X
    CleanUp 4,3,RA,NZ
%endmacro

;Mov Y,abs
%macro OpcEC 0
    Labs
    CheckIO RA
    Mov     Y,[ABSL]
    Test    Y,Y
    CleanUp 4,3,RA,NZ
%endmacro

;Mov A,abs+X
%macro OpcF5 0
    LabsX
    CheckIO RA
    Mov     A,[ABSL]
    Test    A,A
    CleanUp 5,3,RA,NZ
%endmacro

;Mov A,abs+Y
%macro OpcF6 0
    LabsY
    CheckIO RA
    Mov     A,[ABSL]
    Test    A,A
    CleanUp 5,3,RA,NZ
%endmacro

;Mov A,(X)
%macro OpcE6 0
    LX
    CheckIO RD
    Mov     A,[DPI]
    Test    A,A
    CleanUp 3,1,RD,NZ
%endmacro

;Mov A,[dp+X]
%macro OpcE7 0
    LadpX
    CheckIO RA
    Mov     A,[ABSL]
    Test    A,A
    CleanUp 6,2,RA,NZ
%endmacro

;Mov A,[dp]+Y
%macro OpcF7 0
    LadpY
    CheckIO RA
    Mov     A,[ABSL]
    Test    A,A
    CleanUp 6,2,RA,NZ
%endmacro


;===================================================================================================
;MOV - Store Register in Memory
; N V P B H I Z C
;
;Mov dp,A
%macro OpcC4 0
    Ldp
    CheckIO WD
    Mov     [DPI],A
    CleanUp 4,2,WD
%endmacro

;Mov dp,X
%macro OpcD8 0
    Ldp
    CheckIO WD
    Mov     [DPI],X
    CleanUp 4,2,WD
%endmacro

;Mov dp,Y
%macro OpcCB 0
    Ldp
    CheckIO WD
    Mov     [DPI],Y
    CleanUp 4,2,WD
%endmacro

;Mov dp+X,A
%macro OpcD4 0
    LdpX
    CheckIO WD
    Mov     [DPI],A
    CleanUp 5,2,WD
%endmacro

;Mov dp+Y,X
%macro OpcD9 0
    LdpY
    CheckIO WD
    Mov     [DPI],X
    CleanUp 5,2,WD
%endmacro

;Mov dp+X,Y
%macro OpcDB 0
    LdpX
    CheckIO WD
    Mov     [DPI],Y
    CleanUp 5,2,WD
%endmacro

;Mov abs,A
%macro OpcC5 0
    Labs
    CheckIO WA
    Mov     [ABSL],A
    CleanUp 5,3,WA
%endmacro

;Mov abs,X
%macro OpcC9 0
    Labs
    CheckIO WA
    Mov     [ABSL],X
    CleanUp 5,3,WA
%endmacro

;Mov abs,Y
%macro OpcCC 0
    Labs
    CheckIO WA
    Mov     [ABSL],Y
    CleanUp 5,3,WA
%endmacro

;Mov abs+X,A
%macro OpcD5 0
    LabsX
    CheckIO WA
    Mov     [ABSL],A
    CleanUp 6,3,WA
%endmacro

;Mov abs+Y,A
%macro OpcD6 0
    LabsY
    CheckIO WA
    Mov     [ABSL],A
    CleanUp 6,3,WA
%endmacro

;Mov [dp+X],A
%macro OpcC7 0
    LadpX
    CheckIO WA
    Mov     [ABSL],A
    CleanUp 7,2,WA
%endmacro

;Mov [dp]+Y,A
%macro OpcD7 0
    LadpY
    CheckIO WA
    Mov     [ABSL],A
    CleanUp 7,2,WA
%endmacro

;Mov (X),A
%macro OpcC6 0
    LX
    CheckIO WD
    Mov     [DPI],A
    CleanUp 4,1,WD
%endmacro


;===================================================================================================
;MOV - Move Data to Memory
; N V P B H I Z C
;
;Mov dp,#imm
%macro Opc8F 0
    Ldp2
    CheckIO WD
    Mov     DH,[OP1]
    Mov     [DPI],DH
    CleanUp 5,3,WD
%endmacro

;Mov dp,dp
%macro OpcFA 0
    Ldp
    CheckIO RD
    Mov     DH,[DPI]
    RdPost  0
    Ldp2
    CheckIO WD
    Mov     [DPI],DH
    CleanUp 5,3,WD
%endmacro


;===================================================================================================
;MOV - Load Byte with Auto Increase
; N V P B H I Z C
; *           *
;Mov A,(X)+
%macro OpcBF 0
    LX
    CheckIO RD
    Inc     X
    Mov     A,[DPI]
    Test    A,A
    CleanUp 4,1,RD,NZ
%endmacro


;===================================================================================================
;MOV - Store Byte with Auto Increase
; N V P B H I Z C
;
;Mov (X)+,A
%macro OpcAF 0
    LX
    CheckIO WD
    Inc     X
    Mov     [DPI],A
    CleanUp 4,1,WD
%endmacro


;===================================================================================================
;MOV1 - Load Absolute Bit Into Carry
; N V P B H I Z C
;               *
;Mov1 C,mem.bit
%macro OpcAA 0
    Lmbit
    CheckIO RA
    Mov     CL,[ABSL]
    BT      ECX,EDX
    GetC
    CleanUp 4,3,RA
%endmacro


;===================================================================================================
;MOV1 - Store Carry in Absolute Bit
; N V P B H I Z C
;
;Mov1 mem.bit,C
%macro OpcCA 0
    Lmbit
    CheckIO RA                                                                  ;The byte is read, then written back
    CheckIO WA
    Mov     CL,DL
    Mov     DL,[PSW+CF]
    ShL     DL,CL
    Or      [ABSL],DL
    Mov     DL,0FEh
    Or      DL,[PSW+CF]
    ROL     DL,CL
    And     [ABSL],DL
    CleanUp 6,3,WA
%endmacro


;===================================================================================================
;MOVW - Move Word
; N V P B H I Z C
; *           *
;MovW YA,dp
%macro OpcBA 0
    Ldp
    CheckIO RD16
    Mov     A,[DPI]
    Inc     BL
    Mov     Y,[DPI]
    Dec     BL
    Test    YA,YA
    CleanUp 5,2,RD16,NZ
%endmacro

;MovW dp,YA (flags not affected)
%macro OpcDA 0
    Ldp
    CheckIO WD16
    Mov     [DPI],A
    Inc     BL
    Mov     [DPI],Y
    Dec     BL
    CleanUp 5,2,WD16
%endmacro


;===================================================================================================
;MUL - Multiply
; N V P B H I Z C
; *           *
;Mul YA
%macro OpcCF 0
    Mul     Y
    Test    Y,Y                                                                 ;Result is set based on y (high-byte) only
    CleanUp 9,1,na,NZ
%endmacro


;===================================================================================================
;NOT1 - Complement Absolute Bit
; N V P B H I Z C
;
;Not1 mem.bit
%macro OpcEA 0
    Lmbit
    CheckIO RA
    CheckIO WA
    Mov     CL,DL
    Mov     DH,1
    ShL     DH,CL
    XOr     [ABSL],DH
    CleanUp 5,3,WA
%endmacro


;===================================================================================================
;NOTC - Complement Carry Flag
; N V P B H I Z C
;               *
;NotC
%macro OpcED 0
    XOr     byte [PSW+CF],1
    CleanUp 3,1
%endmacro


;===================================================================================================
;OR - Bit-wise Logical Inclusive Or
; N V P B H I Z C
; *           *
;Or A,#imm
%macro Opc08 0
    Or      A,[OP1]
    CleanUp 2,2,na,NZ
%endmacro

;Or A,dp
%macro Opc04 0
    Ldp
    CheckIO RD
    Or      A,[DPI]
    CleanUp 3,2,RD,NZ
%endmacro

;Or A,dp+X
%macro Opc14 0
    LdpX
    CheckIO RD
    Or      A,[DPI]
    CleanUp 4,2,RD,NZ
%endmacro

;Or A,abs
%macro Opc05 0
    Labs
    CheckIO RA
    Or      A,[ABSL]
    CleanUp 4,3,RA,NZ
%endmacro

;Or A,abs+X
%macro Opc15 0
    LabsX
    CheckIO RA
    Or      A,[ABSL]
    CleanUp 5,3,RA,NZ
%endmacro

;Or A,abs+Y
%macro Opc16 0
    LabsY
    CheckIO RA
    Or      A,[ABSL]
    CleanUp 5,3,RA,NZ
%endmacro

;Or A,(X)
%macro Opc06 0
    LX
    CheckIO RD
    Or      A,[DPI]
    CleanUp 3,1,RD,NZ
%endmacro

;Or A,[dp+X]
%macro Opc07 0
    LadpX
    CheckIO RA
    Or      A,[ABSL]
    CleanUp 6,2,RA,NZ
%endmacro

;Or A,[dp]+Y
%macro Opc17 0
    LadpY
    CheckIO RA
    Or      A,[ABSL]
    CleanUp 6,2,RA,NZ
%endmacro

;Or dp,#imm
%macro Opc18 0
    Ldp2
    CheckIO RD
    CheckIO WD
    Mov     DH,[OP1]
    Or      [DPI],DH
    CleanUp 5,3,WD,NZ
%endmacro

;Or dp,dp
%macro Opc09 0
    Ldp
    CheckIO RD
    Mov     DH,[DPI]
    RdPost  0
    Ldp2
    CheckIO RD
    CheckIO WD
    Or      [DPI],DH
    CleanUp 6,3,WD,NZ
%endmacro

;Or (X),(Y)
%macro Opc19 0
    LY
    CheckIO RD
    Mov     DH,[DPI]
    RdPost  0
    LX
    CheckIO RD
    CheckIO WD
    Or      [DPI],DH
    CleanUp 5,1,WD,NZ
%endmacro


;===================================================================================================
;OR1 - Or Carry with Absolute Bit
; N V P B H I Z C
;               *
;Or1 C,mem.bit
%macro Opc0A 0
    Lmbit
    CheckIO RA
    Mov     CL,[ABSL]
    BT      ECX,EDX
    SetC    DL
    Or      [PSW+CF],DL
    CleanUp 5,3,RA
%endmacro

;Or1 C,/mem.bit
%macro Opc2A 0
    Lmbit
    CheckIO RA
    Mov     CL,[ABSL]
    BT      ECX,EDX
    SetNC   DL
    Or      [PSW+CF],DL
    CleanUp 5,3,RA
%endmacro


;===================================================================================================
;PCALL - Call Procedure in Uppermost Page
; N V P B H I Z C
;
;PCall up
%macro Opc4F 0
    LEA     PBX,[RAM+up]
    Mov     BL,[OP1]
    Push    PBX
    Inc     PC
    PushW   PC
    Pop     OP1
    CleanUp 6,na
%endmacro


;===================================================================================================
;POP - Pop Register Off Stack
; N V P B H I Z C
;
;Pop A
%macro OpcAE 0
    PopB    A
    CleanUp 4,1
%endmacro

;Pop X
%macro OpcCE 0
    PopB    X
    CleanUp 4,1
%endmacro

;Pop Y
%macro OpcEE 0
    PopB    Y
    CleanUp 4,1
%endmacro


;===================================================================================================
;POP - Pop Flags Off Stack
; N V P B H I Z C
; ? ? ? ? ? ? ? ?
;Pop PSW
%macro Opc8E 0
    PopB    PS
    ExpPSW
    CleanUp 4,1
%endmacro


;===================================================================================================
;PUSH - Push Register Onto Stack
; N V P B H I Z C
;
;Push A
%macro Opc2D 0
    PushB   A
    CleanUp 4,1
%endmacro

;Push X
%macro Opc4D 0
    PushB   X
    CleanUp 4,1
%endmacro

;Push Y
%macro Opc6D 0
    PushB   Y
    CleanUp 4,1
%endmacro

;Push PSW
%macro Opc0D 0
    CmpPSW
    PushB   PS
    CleanUp 4,1
%endmacro


;===================================================================================================
;RET - Return From Call
; N V P B H I Z C
;
;Ret
%macro Opc6F 0
    PopW    PC
    CleanUp 5,1
%endmacro


;===================================================================================================
;RETI - Return From Interrupt
; N V P B H I Z C
; ? ? ? ? ? ? ? ?
;RetI
%macro Opc7F 0
    PopB    PS
    ExpPSW
    PopW    PC
    CleanUp 6,1
%endmacro


;===================================================================================================
;ROL - Rotate 9-bits Left
; N V P B H I Z C
; *           * *
;RoL A
%macro Opc3C 0
    ShR     byte [PSW+CF],1
    RCL     A,1
    GetC
    Test    A,A
    CleanUp 2,1,na,NZ
%endmacro

;RoL dp
%macro Opc2B 0
    Ldp
    CheckIO RD
    CheckIO WD
    ShR     byte [PSW+CF],1
    RCL     byte [DPI],1
    GetC
    Cmp     byte [DPI],0
    CleanUp 4,2,WD,NZ
%endmacro

;RoL dp+X
%macro Opc3B 0
    LdpX
    CheckIO RD
    CheckIO WD
    ShR     byte [PSW+CF],1
    RCL     byte [DPI],1
    GetC
    Cmp     byte [DPI],0
    CleanUp 5,2,WD,NZ
%endmacro

;RoL abs
%macro Opc2C 0
    Labs
    CheckIO RA
    CheckIO WA
    ShR     byte [PSW+CF],1
    RCL     byte [ABSL],1
    GetC
    Cmp     byte [ABSL],0
    CleanUp 5,3,WA,NZ
%endmacro


;===================================================================================================
;ROR - Rotate 9-bits Right
; N V P B H I Z C
; *           * *
;RoR A
%macro Opc7C 0
    ShR     byte [PSW+CF],1
    RCR     A,1
    GetC
    Test    A,A
    CleanUp 2,1,na,NZ
%endmacro

;RoR dp
%macro Opc6B 0
    Ldp
    CheckIO RD
    CheckIO WD
    ShR     byte [PSW+CF],1
    RCR     byte [DPI],1
    GetC
    Cmp     byte [DPI],0
    CleanUp 4,2,WD,NZ
%endmacro

;RoR dp+X
%macro Opc7B 0
    LdpX
    CheckIO RD
    CheckIO WD
    ShR     byte [PSW+CF],1
    RCR     byte [DPI],1
    GetC
    Cmp     byte [DPI],0
    CleanUp 5,2,WD,NZ
%endmacro

;RoR abs
%macro Opc6C 0
    Labs
    CheckIO RA
    CheckIO WA
    ShR     byte [PSW+CF],1
    RCR     byte [ABSL],1
    GetC
    Cmp     byte [ABSL],0
    CleanUp 5,3,WA,NZ
%endmacro


;===================================================================================================
;SBC - Subtract with Carry
; N V P B H I Z C
; * *     *   * *
;SbC A,#imm
%macro OpcA8 0
    Cmp     byte [PSW+CF],1
    SbB     A,[OP1]
    CleanUp 2,2,na,NVHZCs
%endmacro

;SbC A,dp
%macro OpcA4 0
    Ldp
    CheckIO RD
    Cmp     byte [PSW+CF],1
    SbB     A,[DPI]
    CleanUp 3,2,RD,NVHZCs
%endmacro

;SbC A,dp+X
%macro OpcB4 0
    LdpX
    CheckIO RD
    Cmp     byte [PSW+CF],1
    SbB     A,[DPI]
    CleanUp 4,2,RD,NVHZCs
%endmacro

;SbC A,abs
%macro OpcA5 0
    Labs
    CheckIO RA
    Cmp     byte [PSW+CF],1
    SbB     A,[ABSL]
    CleanUp 4,3,RA,NVHZCs
%endmacro

;SbC A,abs+X
%macro OpcB5 0
    LabsX
    CheckIO RA
    Cmp     byte [PSW+CF],1
    SbB     A,[ABSL]
    CleanUp 5,3,RA,NVHZCs
%endmacro

;SbC A,abs+Y
%macro OpcB6 0
    LabsY
    CheckIO RA
    Cmp     byte [PSW+CF],1
    SbB     A,[ABSL]
    CleanUp 5,3,RA,NVHZCs
%endmacro

;SbC A,(X)
%macro OpcA6 0
    LX
    CheckIO RD
    Cmp     byte [PSW+CF],1
    SbB     A,[DPI]
    CleanUp 3,1,RD,NVHZCs
%endmacro

;SbC A,[dp+X]
%macro OpcA7 0
    LadpX
    CheckIO RA
    Cmp     byte [PSW+CF],1
    SbB     A,[ABSL]
    CleanUp 6,2,RA,NVHZCs
%endmacro

;SbC A,[dp]+Y
%macro OpcB7 0
    LadpY
    CheckIO RA
    Cmp     byte [PSW+CF],1
    SbB     A,[ABSL]
    CleanUp 6,2,RA,NVHZCs
%endmacro

;SbC dp,#imm
%macro OpcB8 0
    Ldp2
    CheckIO RD
    CheckIO WD
    Mov     DH,[OP1]
    Cmp     byte [PSW+CF],1
    SbB     [DPI],DH
    CleanUp 5,3,WD,NVHZCs
%endmacro

;SbC dp,dp
%macro OpcA9 0
    Ldp
    CheckIO RD
    Mov     DH,[DPI]
    RdPost  0
    Ldp2
    CheckIO RD
    CheckIO WD
    Cmp     byte [PSW+CF],1
    SbB     [DPI],DH
    CleanUp 6,3,WD,NVHZCs
%endmacro

;SbC (X),(Y)
%macro OpcB9 0
    LY
    CheckIO RD
    Mov     DH,[DPI]
    RdPost  0
    LX
    CheckIO RD
    CheckIO WD
    Cmp     byte [PSW+CF],1
    SbB     [DPI],DH
    CleanUp 5,1,WD,NVHZCs
%endmacro


;===================================================================================================
;SET1 - Set Bit
; N V P B H I Z C

    ;-----------------------------------------
    ;Set bit
    ;   %1 - Bit to Set (0-7)

    %macro Set 1
        Ldp
        CheckIO RD
        CheckIO WD
        Or      byte [DPI],1 << %1
        CleanUp 4,2,WD
    %endmacro

;Set1 dp.0
%macro Opc02 0
    Set     0
%endmacro

;Set1 dp.1
%macro Opc22 0
    Set     1
%endmacro

;Set1 dp.2
%macro Opc42 0
    Set     2
%endmacro

;Set1 dp.3
%macro Opc62 0
    Set     3
%endmacro

;Set1 dp.4
%macro Opc82 0
    Set     4
%endmacro

;Set1 dp.5
%macro OpcA2 0
    Set     5
%endmacro

;Set1 dp.6
%macro OpcC2 0
    Set     6
%endmacro

;Set1 dp.7
%macro OpcE2 0
    Set     7
%endmacro


;===================================================================================================
;SETC - Set Carry Flag
; N V P B H I Z C
;               1
;SetC
%macro Opc80 0
    Mov     byte [PSW+CF],1
    CleanUp 2,1
%endmacro


;===================================================================================================
;SETP - Set Direct Page Flag
; N V P B H I Z C
;     1
;SetP
%macro Opc40 0
    Mov     byte [PSW+P],1
    CleanUp 2,1
%endmacro


;===================================================================================================
;SLEEP - Suspend the SPC700
; N V P B H I Z C
;
;Sleep
%macro OpcEF 0
    Test    byte [portMod],80h                                                  ;Is the SPC700 sleeping?
    SetZ    DL                                                                  ;   No, erase port status
    Dec     DL
    And     [portMod],DL

    Test    byte [portMod],0Fh                                                  ;Has the 65816 written to the SPC700?
    JNZ     %%WakeUp                                                            ;   Yes, wake up
        Or      byte [portMod],80h                                              ;SPC700 is in sleep mode
        Dec     PC                                                              ;Sleep by repeating the instruction
%if SPEED
        Call    SleepHack
%endif
        CleanUp 3,1

    %%WakeUp:
    Mov     byte [portMod],0
    CleanUp 3,1
%endmacro


;===================================================================================================
;STOP - Stop the SPC700
; N V P B H I Z C
;
;Stop
%macro OpcFF 0
    Dec     PC                                                                  ;Stop execution by repeating the instruction

%if DEBUG
    Test    byte [dbgOpt],SPC_TRACE
    JNZ     %%NoDbg

    Mov     PBX,[pDebug]
    Test    PBX,PBX
    JZ      %%NoDbg
        Sub     dword [clkLeft],3*CPU_CYC
        Jmp     SPCBreak

    %%NoDbg:
%endif

    CleanUp 3,1
%endmacro


;===================================================================================================
;SUBW - Subtract Word
; N V P B H I Z C
; * *     *   * *
;SubW YA,dp
%macro Opc9A 0
    Ldp
    CheckIO RD16
    Mov     DL,[DPI]
    Inc     BL
    Mov     DH,[DPI]
    Dec     BL
%if HALFC
    Mov     CL,Y                                                                ;H is no borrow out of bit 11, not x86 AF (out of bit 3)
    XOr     CL,DH                                                               ;CL = Y ^ high byte of dp
    Sub     YA,DX
    GetNVZCs                                                                    ;Capture the flags before XOr/Test overwrite them
    XOr     CL,Y                                                                ;Bit 4 of (Y ^ dp ^ difference) is the borrow out of bit 11
    Test    CL,10h
    SetZ    [PSW+H]
    CleanUp 5,2,RD16
%else
    Sub     YA,DX
    CleanUp 5,2,RD16,NVZCs
%endif
%endmacro


;===================================================================================================
;TCALL - Call Pointer in Vector Table
; N V P B H I Z C

    ;-----------------------------------------
    ;Table Call
    ;   %1 - Table Index

    %macro TCall 1
        PushW   PC
        Mov     PC,word [((15-%1)*2)+RAM+ipl]
        CleanUp 8,na
    %endmacro

;TCall 0
%macro Opc01 0
    TCall   0
%endmacro

;TCall 1
%macro Opc11 0
    TCall   1
%endmacro

;TCall 2
%macro Opc21 0
    TCall   2
%endmacro

;TCall 3
%macro Opc31 0
    TCall   3
%endmacro

;TCall 4
%macro Opc41 0
    TCall   4
%endmacro

;TCall 5
%macro Opc51 0
    TCall   5
%endmacro

;TCall 6
%macro Opc61 0
    TCall   6
%endmacro

;TCall 7
%macro Opc71 0
    TCall   7
%endmacro

;TCall 8
%macro Opc81 0
    TCall   8
%endmacro

;TCall 9
%macro Opc91 0
    TCall   9
%endmacro

;TCall 10
%macro OpcA1 0
    TCall   10
%endmacro

;TCall 11
%macro OpcB1 0
    TCall   11
%endmacro

;TCall 12
%macro OpcC1 0
    TCall   12
%endmacro

;TCall 13
%macro OpcD1 0
    TCall   13
%endmacro

;TCall 14
%macro OpcE1 0
    TCall   14
%endmacro

;TCall 15
%macro OpcF1 0
    TCall   15
%endmacro


;===================================================================================================
;TCLR1 - Test and Clear Bits with A
; N V P B H I Z C
; *           *
;TClr1 abs
%macro Opc4E 0
    Labs
    CheckIO RA
    CheckIO WA
    Mov     DH,[ABSL]
    Not     A
    And     [ABSL],A
    Not     A
    Cmp     A,DH                                                                ;N and Z from A - old value, a compare as on hardware
    CleanUp 6,3,WA,NZ
%endmacro


;===================================================================================================
;TSET1 - Test and Set Bits with A
; N V P B H I Z C
; *           *
;TSet1 abs
%macro Opc0E 0
    Labs
    CheckIO RA
    CheckIO WA
    Mov     DH,[ABSL]
    Or      [ABSL],A
    Cmp     A,DH                                                                ;N and Z from A - old value, a compare as on hardware
    CleanUp 6,3,WA,NZ
%endmacro


;===================================================================================================
;XCN - Exchange Nybbles
; N V P B H I Z C
; *           *
;XCN A
%macro Opc9F 0
    ROR     A,4
    Test    A,A
    CleanUp 5,1,na,NZ
%endmacro


;===================================================================================================
;Function Register Handlers
;
;These are specific functions to handle data written to the function registers ($F0 to $FF)

;===================================================================================================
;Test (unused)

%macro Func0 0
    Jmp     PBP                                                                 ;Not 'SPCFetch', since a 16-bit write and SetAPURAM set
                                                                                ; PBP to return elsewhere, as the other handlers expect

;This is a bit of code to handle 16-bit writes to the $F0-$FE range.
; During a 16-bit write, EBP is loaded with the address here, and the address of the handler for
; the high byte is pushed onto the stack.  After handling the low byte, the emulator will jump
; here where EBP will be restored then control will be passed to the handler for the high byte.

ALIGN 16
%if DEBUG
    Mov     PBP,[pOpFetch]
%else
    LoadPtr PBP,SPCFetch
%endif

    Ret

%endmacro


;===================================================================================================
;Control
;   Checks control register for ROM reading enable, port reset, and timer enable.

%macro Func1 0
    Mov     BL,[RAM+control]

    ;ROM access ------------------------------
    Mov     DL,[tControl]
    XOr     DL,BL                                                               ;Did ROM access change?
    JNS     %%NoRA                                                              ;   No
        Push    PCX,PSI,PDI

        LoadPtr PSI,extraRAM                                                    ;Setup registers to move data from Extra RAM to
        Mov     DI,ipl                                                          ; IPL region
        Mov     ECX,10h

        Test    BL,BL                                                           ;Is ROM readable?
        JNS     %%NoRR                                                          ;   No, perform move as intended
            XChg    PSI,PDI                                                     ;Reverse original operation, move IPL to Extra RAM
            Rep     MovSD

            Mov     CL,10h                                                      ;Setup registers to move ROM program into IPL region
            LEA     PDI,[PSI-40h]
            LoadPtr PSI,iplROM

        %%NoRR:
        Rep     MovSD                                                           ;Move iplROM or extraRAM to IPL ROM region
        Pop     PDI,PSI,PCX

    %%NoRA:

    ;Clear ports -----------------------------
    Test    BL,30h                                                              ;Was a clear ports command written?
    JZ      %%NoCP                                                              ;   No
        Mov     EDX,EBX
        Not     EDX                                                             ;Reverse command bits
        ShL     EDX,26                                                          ;Create a mask based on bits 5 & 4
        SAR     EDX,15
        SAR     DX,15
        And     dword [RAM+port0],EDX                                           ;Reset in-ports
        And     dword [inPortCp],EDX
        And     dword [flushPort],EDX

    %%NoCP:

    ;Timer control ---------------------------
    Mov     DL,[tControl]                                                       ;DL = Timers currently enabled
    And     BL,87h
    Mov     [tControl],BL                                                       ;Store new timers enabled
    Mov     [RAM+control],BL

    Not     DL
    And     BL,DL                                                               ;BL=1 if new timer=1 and old timer=0
    And     BL,7                                                                ;Has timers been reset?
    JZ      %%NoTR                                                              ;   No, quit
        ;Branching method ---------------------
        ShR     BL,1                                                            ;Need to reset timer 0?
        JNC     %%NoRT0                                                         ;   No
            Mov     DL,[RAM+t0]                                                 ;Get timer register
            Dec     DL
            Mov     [t0Step],DL                                                 ;Reset timer step
            Mov     byte [RAM+c0],0                                             ;Reset counter

        %%NoRT0:
        ShR     BL,1
        JNC     %%NoRT1
            Mov     DL,[RAM+t1]
            Dec     DL
            Mov     [t1Step],DL
            Mov     byte [RAM+c1],0

        %%NoRT1:
        ShR     BL,1
        JNC     %%NoRT2
            Mov     DL,[RAM+t2]
            Dec     DL
            Mov     [t2Step],DL
            Mov     byte [RAM+c2],0

        %%NoRT2:
    %%NoTR:
    Jmp     PBP

%endmacro


;===================================================================================================
;DSP Address
;   Loads $F3 with value indexed in DSP RAM.  In the SNES, reads from registers $80-$FF mirror
;   registers $00-$7F.

%macro Func2 0
    Mov     BL,[RAM+dspAddr]                                                    ;BL = DSP register
    And     EBX,7Fh                                                             ;The MSB of the addr is ignored when getting data
    IdxLd   Mov,CL,dsp,PBX                                                      ;Get byte from DSP RAM
    Mov     [RAM+dspData],CL                                                    ;Store byte in DSP data reg
    Jmp     PBP
%endmacro


;===================================================================================================
;DSP Data
;   Updates the DSP RAM with the value written to the data port, and calls the DSP emulator to
;   handle the new data.

%macro Func3 0
    Test    byte [dbgOpt],SPC_NODSP
    JNZ     %%NoDSP

    Push    PAX
    MovZX   EBX,byte [RAM+dspAddr]
    Mov     AL,[RAM+dspData]
    Call    DSPIn
    Pop     PAX
    Jmp     PBP

    %%NoDSP:
    MovZX   EBX,byte [RAM+dspAddr]
    Test    BL,80h
    JNZ     %%Done                                                              ;Writes to $80-$FF have no effect, as in DSPIn
        Mov     CL,[RAM+dspData]
        Cmp     BL,endx                                                         ;Any write to ENDX clears it, as REndX does
        JNE     %%Store
            XOr     CL,CL

        %%Store:
        IdxSt   Mov,dsp,PBX,CL

    %%Done:
    Jmp     PBP
%endmacro


;===================================================================================================
;Out Ports 0-3
;   Moves data to out port memory, and replaces register with in port value

%macro Func4 0
    Mov     CL,[RAM+port0]                                                      ;Get value written
    Mov     BL,[inPortCp+0]                                                     ;Get value to be read from in port memory (from console)
    Mov     [outPort+0],CL                                                      ;Place value written into out port memory (to console)
    Mov     [outPortCp+0],CL                                                    ;Copy value
    Mov     [RAM+port0],BL                                                      ;Reload register with in port value

    Cmp     byte [scr700int+1],80h                                              ;Waiting for ports interrupt?
    JNE     %%NoInt                                                             ;   No

    Mov     byte [scr700int+1],0                                                ;Interrupt Output = 0
    Jmp     %%Run700

    %%NoInt:
    Test    byte [scr700stf],04h                                                ;Waiting for matched port 0 without SHVC-SOUND?
    JZ      %%NoFlush                                                           ;   No
    Cmp     [flushPort],CL                                                      ;FlushPort[0] = BL?
    JNE     %%NoFlush                                                           ;   No

    And     byte [scr700stf],~0Ch                                               ;Status Flags &= ~0Ch
    Or      byte [scr700stf],02h                                                ;Status Flags |= 02h

    %%Run700:
    Or      byte [scr700stf],20h                                                ;Status Flags |= 20h

    %%NoFlush:
    Jmp     PBP
%endmacro

%macro Func5 0
    Mov     CL,[RAM+port1]
    Mov     BL,[inPortCp+1]
    Mov     [outPort+1],CL
    Mov     [outPortCp+1],CL
    Mov     [RAM+port1],BL

    Cmp     byte [scr700int+1],81h                                              ;Waiting for ports interrupt?
    JNE     %%NoInt                                                             ;   No

    Mov     byte [scr700int+1],0                                                ;Interrupt Output = 0
    Or      byte [scr700stf],20h                                                ;Status Flags |= 20h

    %%NoInt:
    Jmp     PBP
%endmacro

%macro Func6 0
    Mov     CL,[RAM+port2]
    Mov     BL,[inPortCp+2]
    Mov     [outPort+2],CL
    Mov     [outPortCp+2],CL
    Mov     [RAM+port2],BL

    Cmp     byte [scr700int+1],82h                                              ;Waiting for ports interrupt?
    JNE     %%NoInt                                                             ;   No

    Mov     byte [scr700int+1],0                                                ;Interrupt Output = 0
    Or      byte [scr700stf],20h                                                ;Status Flags |= 20h

    %%NoInt:
    Jmp     PBP
%endmacro

%macro Func7 0
    Mov     CL,[RAM+port3]
    Mov     BL,[inPortCp+3]
    Mov     [outPort+3],CL
    Mov     [outPortCp+3],CL
    Mov     [RAM+port3],BL

    Cmp     byte [scr700int+1],83h                                              ;Waiting for ports interrupt?
    JNE     %%NoInt                                                             ;   No

    Mov     byte [scr700int+1],0                                                ;Interrupt Output = 0
    Or      byte [scr700stf],20h                                                ;Status Flags |= 20h

    %%NoInt:
    Jmp     PBP
%endmacro


;===================================================================================================
;Unused
;   No special handling is associated with registers $F8 and $F9

%macro Func8 0
    Jmp     PBP
%endmacro

%macro Func9 0
    Jmp     PBP
%endmacro


;===================================================================================================
;Timers 0-2
;   In reality, reading the timer registers always returns 00

%macro FuncA 0
    Jmp     PBP
%endmacro

%macro FuncB 0
    Jmp     PBP
%endmacro

%macro FuncC 0
    Jmp     PBP
%endmacro


;===================================================================================================
;Counters 0-2
;  The counter registers cannot be written to.  In the unlikely event that they are, this hack will
;  reset them to keep things from going awry.

%macro FuncD 0
    Mov     byte [RAM+c0],0
    Jmp     PBP
%endmacro

%macro FuncE 0
    Mov     byte [RAM+c1],0
    Jmp     PBP
%endmacro

%macro FuncF 0
    Mov     byte [RAM+c2],0
    Jmp     PBP
%endmacro


;===================================================================================================
;Build Opcode Table
;
;Arrange all the opcoder emulators in order.  (This was a lot easier with MASM's FORC macro.)

ALIGN 16
Opc00:  Opc00
ALIGN 16
Opc01:  Opc01
ALIGN 16
Opc02:  Opc02
ALIGN 16
Opc03:  Opc03
ALIGN 16
Opc04:  Opc04
ALIGN 16
Opc05:  Opc05
ALIGN 16
Opc06:  Opc06
ALIGN 16
Opc07:  Opc07
ALIGN 16
Opc08:  Opc08
ALIGN 16
Opc09:  Opc09
ALIGN 16
Opc0A:  Opc0A
ALIGN 16
Opc0B:  Opc0B
ALIGN 16
Opc0C:  Opc0C
ALIGN 16
Opc0D:  Opc0D
ALIGN 16
Opc0E:  Opc0E
ALIGN 16
Opc0F:  Opc0F
ALIGN 16
Opc10:  Opc10
ALIGN 16
Opc11:  Opc11
ALIGN 16
Opc12:  Opc12
ALIGN 16
Opc13:  Opc13
ALIGN 16
Opc14:  Opc14
ALIGN 16
Opc15:  Opc15
ALIGN 16
Opc16:  Opc16
ALIGN 16
Opc17:  Opc17
ALIGN 16
Opc18:  Opc18
ALIGN 16
Opc19:  Opc19
ALIGN 16
Opc1A:  Opc1A
ALIGN 16
Opc1B:  Opc1B
ALIGN 16
Opc1C:  Opc1C
ALIGN 16
Opc1D:  Opc1D
ALIGN 16
Opc1E:  Opc1E
ALIGN 16
Opc1F:  Opc1F
ALIGN 16
Opc20:  Opc20
ALIGN 16
Opc21:  Opc21
ALIGN 16
Opc22:  Opc22
ALIGN 16
Opc23:  Opc23
ALIGN 16
Opc24:  Opc24
ALIGN 16
Opc25:  Opc25
ALIGN 16
Opc26:  Opc26
ALIGN 16
Opc27:  Opc27
ALIGN 16
Opc28:  Opc28
ALIGN 16
Opc29:  Opc29
ALIGN 16
Opc2A:  Opc2A
ALIGN 16
Opc2B:  Opc2B
ALIGN 16
Opc2C:  Opc2C
ALIGN 16
Opc2D:  Opc2D
ALIGN 16
Opc2E:  Opc2E
ALIGN 16
Opc2F:  Opc2F
ALIGN 16
Opc30:  Opc30
ALIGN 16
Opc31:  Opc31
ALIGN 16
Opc32:  Opc32
ALIGN 16
Opc33:  Opc33
ALIGN 16
Opc34:  Opc34
ALIGN 16
Opc35:  Opc35
ALIGN 16
Opc36:  Opc36
ALIGN 16
Opc37:  Opc37
ALIGN 16
Opc38:  Opc38
ALIGN 16
Opc39:  Opc39
ALIGN 16
Opc3A:  Opc3A
ALIGN 16
Opc3B:  Opc3B
ALIGN 16
Opc3C:  Opc3C
ALIGN 16
Opc3D:  Opc3D
ALIGN 16
Opc3E:  Opc3E
ALIGN 16
Opc3F:  Opc3F
ALIGN 16
Opc40:  Opc40
ALIGN 16
Opc41:  Opc41
ALIGN 16
Opc42:  Opc42
ALIGN 16
Opc43:  Opc43
ALIGN 16
Opc44:  Opc44
ALIGN 16
Opc45:  Opc45
ALIGN 16
Opc46:  Opc46
ALIGN 16
Opc47:  Opc47
ALIGN 16
Opc48:  Opc48
ALIGN 16
Opc49:  Opc49
ALIGN 16
Opc4A:  Opc4A
ALIGN 16
Opc4B:  Opc4B
ALIGN 16
Opc4C:  Opc4C
ALIGN 16
Opc4D:  Opc4D
ALIGN 16
Opc4E:  Opc4E
ALIGN 16
Opc4F:  Opc4F
ALIGN 16
Opc50:  Opc50
ALIGN 16
Opc51:  Opc51
ALIGN 16
Opc52:  Opc52
ALIGN 16
Opc53:  Opc53
ALIGN 16
Opc54:  Opc54
ALIGN 16
Opc55:  Opc55
ALIGN 16
Opc56:  Opc56
ALIGN 16
Opc57:  Opc57
ALIGN 16
Opc58:  Opc58
ALIGN 16
Opc59:  Opc59
ALIGN 16
Opc5A:  Opc5A
ALIGN 16
Opc5B:  Opc5B
ALIGN 16
Opc5C:  Opc5C
ALIGN 16
Opc5D:  Opc5D
ALIGN 16
Opc5E:  Opc5E
ALIGN 16
Opc5F:  Opc5F
ALIGN 16
Opc60:  Opc60
ALIGN 16
Opc61:  Opc61
ALIGN 16
Opc62:  Opc62
ALIGN 16
Opc63:  Opc63
ALIGN 16
Opc64:  Opc64
ALIGN 16
Opc65:  Opc65
ALIGN 16
Opc66:  Opc66
ALIGN 16
Opc67:  Opc67
ALIGN 16
Opc68:  Opc68
ALIGN 16
Opc69:  Opc69
ALIGN 16
Opc6A:  Opc6A
ALIGN 16
Opc6B:  Opc6B
ALIGN 16
Opc6C:  Opc6C
ALIGN 16
Opc6D:  Opc6D
ALIGN 16
Opc6E:  Opc6E
ALIGN 16
Opc6F:  Opc6F
ALIGN 16
Opc70:  Opc70
ALIGN 16
Opc71:  Opc71
ALIGN 16
Opc72:  Opc72
ALIGN 16
Opc73:  Opc73
ALIGN 16
Opc74:  Opc74
ALIGN 16
Opc75:  Opc75
ALIGN 16
Opc76:  Opc76
ALIGN 16
Opc77:  Opc77
ALIGN 16
Opc78:  Opc78
ALIGN 16
Opc79:  Opc79
ALIGN 16
Opc7A:  Opc7A
ALIGN 16
Opc7B:  Opc7B
ALIGN 16
Opc7C:  Opc7C
ALIGN 16
Opc7D:  Opc7D
ALIGN 16
Opc7E:  Opc7E
ALIGN 16
Opc7F:  Opc7F
ALIGN 16
Opc80:  Opc80
ALIGN 16
Opc81:  Opc81
ALIGN 16
Opc82:  Opc82
ALIGN 16
Opc83:  Opc83
ALIGN 16
Opc84:  Opc84
ALIGN 16
Opc85:  Opc85
ALIGN 16
Opc86:  Opc86
ALIGN 16
Opc87:  Opc87
ALIGN 16
Opc88:  Opc88
ALIGN 16
Opc89:  Opc89
ALIGN 16
Opc8A:  Opc8A
ALIGN 16
Opc8B:  Opc8B
ALIGN 16
Opc8C:  Opc8C
ALIGN 16
Opc8D:  Opc8D
ALIGN 16
Opc8E:  Opc8E
ALIGN 16
Opc8F:  Opc8F
ALIGN 16
Opc90:  Opc90
ALIGN 16
Opc91:  Opc91
ALIGN 16
Opc92:  Opc92
ALIGN 16
Opc93:  Opc93
ALIGN 16
Opc94:  Opc94
ALIGN 16
Opc95:  Opc95
ALIGN 16
Opc96:  Opc96
ALIGN 16
Opc97:  Opc97
ALIGN 16
Opc98:  Opc98
ALIGN 16
Opc99:  Opc99
ALIGN 16
Opc9A:  Opc9A
ALIGN 16
Opc9B:  Opc9B
ALIGN 16
Opc9C:  Opc9C
ALIGN 16
Opc9D:  Opc9D
ALIGN 16
Opc9E:  Opc9E
ALIGN 16
Opc9F:  Opc9F
ALIGN 16
OpcA0:  OpcA0
ALIGN 16
OpcA1:  OpcA1
ALIGN 16
OpcA2:  OpcA2
ALIGN 16
OpcA3:  OpcA3
ALIGN 16
OpcA4:  OpcA4
ALIGN 16
OpcA5:  OpcA5
ALIGN 16
OpcA6:  OpcA6
ALIGN 16
OpcA7:  OpcA7
ALIGN 16
OpcA8:  OpcA8
ALIGN 16
OpcA9:  OpcA9
ALIGN 16
OpcAA:  OpcAA
ALIGN 16
OpcAB:  OpcAB
ALIGN 16
OpcAC:  OpcAC
ALIGN 16
OpcAD:  OpcAD
ALIGN 16
OpcAE:  OpcAE
ALIGN 16
OpcAF:  OpcAF
ALIGN 16
OpcB0:  OpcB0
ALIGN 16
OpcB1:  OpcB1
ALIGN 16
OpcB2:  OpcB2
ALIGN 16
OpcB3:  OpcB3
ALIGN 16
OpcB4:  OpcB4
ALIGN 16
OpcB5:  OpcB5
ALIGN 16
OpcB6:  OpcB6
ALIGN 16
OpcB7:  OpcB7
ALIGN 16
OpcB8:  OpcB8
ALIGN 16
OpcB9:  OpcB9
ALIGN 16
OpcBA:  OpcBA
ALIGN 16
OpcBB:  OpcBB
ALIGN 16
OpcBC:  OpcBC
ALIGN 16
OpcBD:  OpcBD
ALIGN 16
OpcBE:  OpcBE
ALIGN 16
OpcBF:  OpcBF
ALIGN 16
OpcC0:  OpcC0
ALIGN 16
OpcC1:  OpcC1
ALIGN 16
OpcC2:  OpcC2
ALIGN 16
OpcC3:  OpcC3
ALIGN 16
OpcC4:  OpcC4
ALIGN 16
OpcC5:  OpcC5
ALIGN 16
OpcC6:  OpcC6
ALIGN 16
OpcC7:  OpcC7
ALIGN 16
OpcC8:  OpcC8
ALIGN 16
OpcC9:  OpcC9
ALIGN 16
OpcCA:  OpcCA
ALIGN 16
OpcCB:  OpcCB
ALIGN 16
OpcCC:  OpcCC
ALIGN 16
OpcCD:  OpcCD
ALIGN 16
OpcCE:  OpcCE
ALIGN 16
OpcCF:  OpcCF
ALIGN 16
OpcD0:  OpcD0
ALIGN 16
OpcD1:  OpcD1
ALIGN 16
OpcD2:  OpcD2
ALIGN 16
OpcD3:  OpcD3
ALIGN 16
OpcD4:  OpcD4
ALIGN 16
OpcD5:  OpcD5
ALIGN 16
OpcD6:  OpcD6
ALIGN 16
OpcD7:  OpcD7
ALIGN 16
OpcD8:  OpcD8
ALIGN 16
OpcD9:  OpcD9
ALIGN 16
OpcDA:  OpcDA
ALIGN 16
OpcDB:  OpcDB
ALIGN 16
OpcDC:  OpcDC
ALIGN 16
OpcDD:  OpcDD
ALIGN 16
OpcDE:  OpcDE
ALIGN 16
OpcDF:  OpcDF
ALIGN 16
OpcE0:  OpcE0
ALIGN 16
OpcE1:  OpcE1
ALIGN 16
OpcE2:  OpcE2
ALIGN 16
OpcE3:  OpcE3
ALIGN 16
OpcE4:  OpcE4
ALIGN 16
OpcE5:  OpcE5
ALIGN 16
OpcE6:  OpcE6
ALIGN 16
OpcE7:  OpcE7
ALIGN 16
OpcE8:  OpcE8
ALIGN 16
OpcE9:  OpcE9
ALIGN 16
OpcEA:  OpcEA
ALIGN 16
OpcEB:  OpcEB
ALIGN 16
OpcEC:  OpcEC
ALIGN 16
OpcED:  OpcED
ALIGN 16
OpcEE:  OpcEE
ALIGN 16
OpcEF:  OpcEF
ALIGN 16
OpcF0:  OpcF0
ALIGN 16
OpcF1:  OpcF1
ALIGN 16
OpcF2:  OpcF2
ALIGN 16
OpcF3:  OpcF3
ALIGN 16
OpcF4:  OpcF4
ALIGN 16
OpcF5:  OpcF5
ALIGN 16
OpcF6:  OpcF6
ALIGN 16
OpcF7:  OpcF7
ALIGN 16
OpcF8:  OpcF8
ALIGN 16
OpcF9:  OpcF9
ALIGN 16
OpcFA:  OpcFA
ALIGN 16
OpcFB:  OpcFB
ALIGN 16
OpcFC:  OpcFC
ALIGN 16
OpcFD:  OpcFD
ALIGN 16
OpcFE:  OpcFE
ALIGN 16
OpcFF:  OpcFF

ALIGN 16
Func0:  Func0
ALIGN 16
Func1:  Func1
ALIGN 16
Func2:  Func2
ALIGN 16
Func3:  Func3
ALIGN 16
Func4:  Func4
ALIGN 16
Func5:  Func5
ALIGN 16
Func6:  Func6
ALIGN 16
Func7:  Func7
ALIGN 16
Func8:  Func8
ALIGN 16
Func9:  Func9
ALIGN 16
FuncA:  FuncA
ALIGN 16
FuncB:  FuncB
ALIGN 16
FuncC:  FuncC
ALIGN 16
FuncD:  FuncD
ALIGN 16
FuncE:  FuncE
ALIGN 16
FuncF:  FuncF
ALIGN 16
FuncZ:  Jmp PBP
